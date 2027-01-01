import 'dart:async';
import 'dart:convert';
import 'dart:io' show Socket;
import 'package:apivideo_live_stream/apivideo_live_stream.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:http/http.dart' as http;
import 'package:permission_handler/permission_handler.dart';
import 'package:purchases_flutter/purchases_flutter.dart';
import 'package:simple_icons/simple_icons.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

const apiBase = 'https://unsx52uzj2q9.ample.run';
const googleWebClientId = String.fromEnvironment('GOOGLE_WEB_CLIENT_ID');
// Firebase (push messages like "your stream dropped"). These values identify the app; they are not passwords.
const firebaseOptions = FirebaseOptions(
  apiKey: 'AIzaSyByaO3T83T6eE8uWBE93l7EobM4eET6sYM',
  appId: '1:149110372934:android:481193293a638556eba847',
  messagingSenderId: '149110372934',
  projectId: 'screamer-407dc',
);
// What happened when the phone tried to register for push messages (shown in Account).
final ValueNotifier<String> pushStatus = ValueNotifier<String>('Starting...');
// Where to find the stream key on each platform, and a server address when it is always the same.
const platformTips = {
  'youtube': 'Easiest: tap Connect automatically. By hand: YouTube Studio > Go live > Stream > copy Stream URL and Stream key.',
  'twitch': 'Twitch dashboard > Settings > Stream > Primary Stream key. Server: rtmp://live.twitch.tv/app',
  'facebook': 'Facebook Live Producer (facebook.com/live/producer) > Streaming software > copy Server URL and Stream key.',
  'kick': 'Kick > Creator Dashboard > Stream Manager > copy Stream URL and Stream key.',
  'rumble': 'Rumble > Upload > Go live > copy the Server and the Stream key.',
  'x': 'X Media Studio > Producer > create a broadcast > copy Server URL and Stream key (needs Premium or Media Studio access).',
  'linkedin': 'LinkedIn Live > Create event > Stream with Streaming software > copy Stream URL and Stream key (needs Live access).',
  'tiktok': 'TikTok LIVE Studio or tiktok.com/live > Go LIVE with streaming software > copy Server URL and Stream key (needs LIVE access).',
  'instagram': 'Instagram on desktop > Live Producer > copy Stream URL and Stream key (needs LIVE access).',
};
const platformDefaultUrls = {
  'youtube': 'rtmp://a.rtmp.youtube.com/live2',
  'twitch': 'rtmp://live.twitch.tv/app',
  'facebook': 'rtmps://live-api-s.facebook.com:443/rtmp/',
  'rumble': 'rtmp://rtmp.rumble.com/live',
};
const platformNames = ['youtube', 'twitch', 'tiktok', 'instagram', 'facebook', 'kick', 'rumble', 'x', 'linkedin'];

const appVersion = 'v41';

// Messages received while the app is open (shown in Account > Notifications).
final ValueNotifier<List<String>> inbox = ValueNotifier<List<String>>([]);
final ValueNotifier<ThemeMode> themeMode = ValueNotifier<ThemeMode>(ThemeMode.system);
// Any screen can ask the home screen to open a tab (0 = Platforms, 1 = Go Live, ...).
final ValueNotifier<int?> requestedTab = ValueNotifier<int?>(null);
final ValueNotifier<int> sessionEnded = ValueNotifier<int>(0); // bumps when the server says the login ended
final ValueNotifier<int> studioTabRequest = ValueNotifier<int>(0); // 0 platforms, 1 captions, 2 schedule
// Developer tools are hidden until you tap the version text at the bottom of Account 7 times.
final ValueNotifier<bool> devMode = ValueNotifier<bool>(false);
// Developer test: pretend there is a problem while live ('ytdown' or 'weak'). Cleared when the stream stops.
final ValueNotifier<String> simulate = ValueNotifier<String>('');
int errorCounter = 0;

// A short diary of what the app did (newest last). Used by "Copy debug report" in Account.
final List<String> appLog = [];
final Map<String, String> debugState = {};
void logEvent(String what) {
  final t = DateTime.now().toIso8601String().substring(11, 19);
  appLog.add('$t $what');
  final low = what.toLowerCase();
  if (low.contains('fail') || low.contains('error')) errorCounter++;
  if (appLog.length > 150) appLog.removeAt(0);
}

// Turns technical errors into plain words with a next step. Unknown errors are shown as they are.
String friendly(Object? e) {
  final t = (e ?? '').toString();
  final l = t.toLowerCase();
  if (l.contains('no internet')) return 'No internet. Check your data or Wi-Fi, then try again.';
  if (l.contains('missingplugin')) return 'The camera tool got confused. It was reset. Try again.';
  if (l.contains('session has been closed')) return 'Android closed the camera while Screamer was in the background. Keep Screamer open on the screen while streaming.';
  if (l.contains('invalid stream key')) return 'A platform said the stream key is wrong. Open Platforms and save a fresh key.';
  if (l.contains('streampackerror')) return 'The video connection dropped. In Local mode this usually means a platform refused the stream key. Look in Termux for "Invalid stream key", then save a fresh key in Platforms.';
  if (l.contains('failed_to_start_stream') || l.contains('failed to connect')) return 'The camera could not connect to the relay. In Local mode: paste the command in Termux, wait until Screamer says "Termux is ready", then tap START.';
  if (l.contains('permission')) return 'Screamer needs camera and microphone permission. Allow them in Android settings, then try again.';
  if (l.contains('timeout') || l.contains('timed out')) return 'The connection took too long. Check your internet and try again.';
  return t;
}

// Hides anything that looks like a key or token (long runs of letters and digits) before text is copied out.
String scrub(String t) => t.replaceAll(RegExp(r'[A-Za-z0-9_\-]{24,}'), '****');

// Keeps long error texts from overflowing the screen.
String shortText(Object? e, [int max = 220]) {
  final t = (e ?? '').toString().replaceAll('\n', ' ');
  return t.length <= max ? t : '${t.substring(0, max)}...';
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  FlutterError.onError = (d) => logEvent('Flutter error: ${shortText(d.exception, 160)}');
  final t = await AppPrefs.read('theme');
  devMode.value = (await AppPrefs.read('dev')) == '1';
  themeMode.value = t == 'light' ? ThemeMode.light : (t == 'system' ? ThemeMode.system : ThemeMode.dark);
  runApp(const ScreamerApp());
}

class ApiError implements Exception {
  final String message;
  final bool upgrade;
  ApiError(this.message, {this.upgrade = false});
  @override
  String toString() => message;
}

class Api {
  static const _store = FlutterSecureStorage();
  static String? token;

  static Future<Map<String, dynamic>> call(String method, String path, [Map<String, dynamic>? body]) async {
    final uri = Uri.parse('$apiBase$path');
    final headers = {'Content-Type': 'application/json', if (token != null) 'Authorization': 'Bearer $token'};
    http.Response r;
    try {
      final enc = body == null ? null : jsonEncode(body);
      switch (method) {
        case 'GET':
          r = await http.get(uri, headers: headers).timeout(const Duration(seconds: 40));
          break;
        case 'PUT':
          r = await http.put(uri, headers: headers, body: enc).timeout(const Duration(seconds: 40));
          break;
        case 'DELETE':
          r = await http.delete(uri, headers: headers).timeout(const Duration(seconds: 40));
          break;
        default:
          r = await http.post(uri, headers: headers, body: enc ?? '{}').timeout(const Duration(seconds: 40));
      }
    } on TimeoutException {
      throw ApiError('The server is taking too long to answer. Wait a moment and try again.');
    } catch (_) {
      throw ApiError('No internet connection. Please try again.');
    }
    Map<String, dynamic> data = {};
    try {
      data = jsonDecode(r.body) as Map<String, dynamic>;
    } catch (_) {}
    if (r.statusCode == 401 && token != null) {
      final m = (data['error']?.toString() ?? '').toLowerCase();
      if (m.contains('please sign in') || m.contains('session ended')) {
        await clear();
        sessionEnded.value++;
        throw ApiError('Your session ended. Please sign in again.');
      }
    }
    if (r.statusCode >= 400) {
      throw ApiError(data['error']?.toString() ?? 'Something went wrong (${r.statusCode}).', upgrade: data['upgrade'] == true);
    }
    return data;
  }

  static Future<void> loadToken() async => token = await _store.read(key: 'token');
  static Future<void> saveToken(String t) async {
    token = t;
    await _store.write(key: 'token', value: t);
  }
  static Future<void> clear() async {
    token = null;
    await _store.delete(key: 'token');
  }
}

class ScreamerApp extends StatelessWidget {
  const ScreamerApp({super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<ThemeMode>(
        valueListenable: themeMode,
        builder: (context, mode, _) => MaterialApp(
          title: 'Screamer',
          theme: screamerTheme(Brightness.light),
          darkTheme: screamerTheme(Brightness.dark),
          themeMode: mode,
          home: const Gate(),
        ),
      );
}

// ---------- look and feel (v17) ----------

const Color brandRed = Color(0xFFFF4B4B); // LIVE and danger only
const Color brandPurple = Color(0xFF8B5CF6); // the Screamer accent

ThemeData screamerTheme(Brightness b) {
  final dark = b == Brightness.dark;
  final bg = dark ? const Color(0xFF09090F) : const Color(0xFFF7F6FB);
  final surface = dark ? const Color(0xFF151521) : Colors.white;
  final line = dark ? const Color(0xFF26243A) : const Color(0xFFE6E3F0);
  final text = dark ? const Color(0xFFF7F6FC) : const Color(0xFF15131F);
  final muted = dark ? const Color(0xFFA3A0B3) : const Color(0xFF5F5C70);
  final scheme = ColorScheme.fromSeed(seedColor: brandPurple, brightness: b).copyWith(
    primary: dark ? brandPurple : const Color(0xFF6D4BC3),
    onPrimary: Colors.white,
    primaryContainer: dark ? const Color(0xFF2A2150) : const Color(0xFFEDE7FF),
    onPrimaryContainer: text,
    surface: surface,
    onSurface: text,
    onSurfaceVariant: muted,
    outlineVariant: line,
    surfaceTint: Colors.transparent,
  );
  return ThemeData(
    useMaterial3: true,
    brightness: b,
    colorScheme: scheme,
    scaffoldBackgroundColor: bg,
    canvasColor: bg,
    appBarTheme: AppBarTheme(
      backgroundColor: bg,
      foregroundColor: text,
      elevation: 0,
      scrolledUnderElevation: 0,
      surfaceTintColor: Colors.transparent,
      centerTitle: false,
      titleTextStyle: TextStyle(fontSize: 24, fontWeight: FontWeight.w800, color: text),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: surface,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      height: 68,
      indicatorColor: brandPurple.withAlpha(60),
      labelTextStyle: WidgetStatePropertyAll(TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: muted)),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(64, 48),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        textStyle: const TextStyle(fontWeight: FontWeight.w700),
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith((st) => st.contains(WidgetState.selected) ? Colors.white : muted),
      trackColor: WidgetStateProperty.resolveWith((st) => st.contains(WidgetState.selected) ? brandPurple : line),
      trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: dark ? const Color(0xFF1D1B2B) : const Color(0xFFF0EEF8),
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: BorderSide.none),
    ),
  );
}

// A rounded panel with a thin border. Used instead of the stock Card so every screen looks the same.
class SurfaceCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry margin;
  final EdgeInsetsGeometry padding;
  const SurfaceCard({super.key, required this.child, this.margin = const EdgeInsets.fromLTRB(16, 0, 16, 12), this.padding = EdgeInsets.zero});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      margin: margin,
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: Padding(padding: padding, child: child),
      ),
    );
  }
}

Widget sectionLabel(BuildContext context, String text) => Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 16, 8),
      child: Text(text.toUpperCase(), style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, letterSpacing: 1.1, color: Theme.of(context).colorScheme.onSurfaceVariant)),
    );

Widget settingsGroup(BuildContext context, List<Widget> kids) {
  final line = Theme.of(context).colorScheme.outlineVariant;
  final out = <Widget>[];
  for (var i = 0; i < kids.length; i++) {
    if (i > 0) out.add(Divider(height: 1, thickness: 1, indent: 56, color: line));
    out.add(kids[i]);
  }
  return SurfaceCard(child: ClipRRect(borderRadius: BorderRadius.circular(18), child: Column(children: out)));
}

String capFirst(String x) {
  const special = {'youtube': 'YouTube', 'tiktok': 'TikTok', 'linkedin': 'LinkedIn'};
  return special[x.toLowerCase()] ?? (x.isEmpty ? x : x[0].toUpperCase() + x.substring(1));
}

// "My numbers": a summary of every stream remembered on this phone. Shown at the top of Insights.
Widget myNumbersCard(BuildContext context, List<Map<String, dynamic>> log) {
  final t = Theme.of(context).textTheme;
  final muted = Theme.of(context).colorScheme.onSurfaceVariant;
  if (log.isEmpty) {
    return SurfaceCard(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      child: Text('My numbers: they start after your first stream on this version. Everything is saved on this phone.', style: t.bodyMedium?.copyWith(color: muted)),
    );
  }
  final now = DateTime.now();
  var secs = 0, week = 0, weekSecs = 0;
  var mb = 0.0;
  for (final r in log) {
    final sc = ((r['secs'] as num?) ?? 0).toInt();
    secs += sc;
    mb += ((r['mb'] as num?) ?? 0).toDouble();
    final at = DateTime.tryParse('${r['at']}');
    if (at != null && now.difference(at).inDays < 7) {
      week++;
      weekSecs += sc;
    }
  }
  final days = <String>{};
  for (final r in log) {
    final a = DateTime.tryParse('${r['at']}');
    if (a != null) {
      final d = a.toLocal();
      days.add('${d.year}-${d.month}-${d.day}');
    }
  }
  var streak = 0;
  var cur = DateTime(now.year, now.month, now.day);
  if (!days.contains('${cur.year}-${cur.month}-${cur.day}')) cur = cur.subtract(const Duration(days: 1));
  while (days.contains('${cur.year}-${cur.month}-${cur.day}')) {
    streak++;
    cur = cur.subtract(const Duration(days: 1));
  }
  final dayWord = streak == 1 ? 'day' : 'days';
  final last = log.last;
  final lastAt = DateTime.tryParse('${last['at']}');
  String data(double m) => m >= 1000 ? '${(m / 1000).toStringAsFixed(2)} GB' : '${m.toStringAsFixed(0)} MB';
  Widget stat(String value, String label) => Expanded(
        child: Column(children: [
          Text(value, style: t.titleLarge?.copyWith(fontWeight: FontWeight.w800)),
          const SizedBox(height: 2),
          Text(label, style: t.bodySmall?.copyWith(color: muted)),
        ]),
      );
  return SurfaceCard(
    margin: const EdgeInsets.only(bottom: 12),
    padding: const EdgeInsets.all(16),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('My numbers', style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
      const SizedBox(height: 12),
      Row(children: [stat('${log.length}', 'streams'), stat(fmtHMShort(secs), 'time live'), stat(data(mb), 'data (est.)')]),
      const SizedBox(height: 12),
      Text('This week: $week streams, ${fmtHM(weekSecs)}', style: t.bodyMedium),
      const SizedBox(height: 2),
      Text(streak > 0 ? 'Streak: $streak $dayWord in a row' : 'Streak: go live today to start one', style: t.bodyMedium),
      const SizedBox(height: 2),
      Text('Last stream: ${lastAt == null ? '-' : fmtWhen(lastAt.toLocal())}, ${fmtDuration(((last['secs'] as num?) ?? 0).toInt())}, ${((last['platforms'] as List?) ?? []).join(', ')}', style: t.bodySmall?.copyWith(color: muted)),
      const SizedBox(height: 6),
      Text('Counted on this phone. Data is an estimate, not a measurement.', style: t.bodySmall?.copyWith(color: muted)),
    ]),
  );
}

class Gate extends StatefulWidget {
  const Gate({super.key});
  @override
  State<Gate> createState() => _GateState();
}

class _GateState extends State<Gate> {
  bool loading = true;
  void onEnded() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    sessionEnded.addListener(onEnded);
    Api.loadToken().then((_) => setState(() => loading = false));
  }

  @override
  void dispose() {
    sessionEnded.removeListener(onEnded);
    super.dispose();
  }
  @override
  Widget build(BuildContext context) {
    if (loading) return const Scaffold(body: Center(child: CircularProgressIndicator()));
    return Api.token == null
        ? LoginScreen(onDone: () => setState(() {}))
        : HomeScreen(onSignOut: () async {
            await Api.clear();
            setState(() {});
          });
  }
}

class LoginScreen extends StatefulWidget {
  final VoidCallback onDone;
  const LoginScreen({super.key, required this.onDone});
  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  String? error;
  bool busy = false;

  Future<void> signIn() async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      if (googleWebClientId.isEmpty) throw ApiError('This build has no Google client ID yet.');
      final g = GoogleSignIn(scopes: ['email'], serverClientId: googleWebClientId);
      final account = await g.signIn();
      if (account == null) throw ApiError('Sign in was cancelled.');
      final auth = await account.authentication;
      if (auth.idToken == null) throw ApiError('Google did not return a sign-in token.');
      final res = await Api.call('POST', '/auth/google', {'idToken': auth.idToken});
      await Api.saveToken(res['token'] as String);
      widget.onDone();
    } catch (e) {
      setState(() => error = e.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        body: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            const Text('Screamer', textAlign: TextAlign.center, style: TextStyle(fontSize: 40, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text('Go live everywhere with one tap.', textAlign: TextAlign.center),
            const SizedBox(height: 32),
            FilledButton(onPressed: busy ? null : signIn, child: Text(busy ? 'Signing in...' : 'Sign in with Google')),
            if (error != null) Padding(padding: const EdgeInsets.only(top: 16), child: Text(error!, style: const TextStyle(color: Colors.red))),
          ]),
        ),
      );
}

class HomeScreen extends StatefulWidget {
  final VoidCallback onSignOut;
  const HomeScreen({super.key, required this.onSignOut});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  int tab = 0;
  final Set<int> visited = {0};

  @override
  void initState() {
    super.initState();
    requestedTab.addListener(onTabRequest);
    registerPush();
  }

  void onTabRequest() {
    final t = requestedTab.value;
    if (t == null) return;
    requestedTab.value = null;
    if (mounted) {
      setState(() {
        tab = t;
        visited.add(t);
      });
    }
  }

  @override
  void dispose() {
    requestedTab.removeListener(onTabRequest);
    super.dispose();
  }

  // Asks for notification permission and gives the server this phone's push address.
  // Any problem here is ignored: push messages are a bonus, the app must work without them.
  Future<void> registerPush() async {
    String step = 'starting Firebase';
    try {
      await Firebase.initializeApp(options: firebaseOptions);
      final messaging = FirebaseMessaging.instance;
      step = 'asking permission';
      final perm = await messaging.requestPermission();
      if (perm.authorizationStatus == AuthorizationStatus.denied) {
        pushStatus.value = 'Notifications are switched off for Screamer. Turn them on in Android settings.';
      }
      Future<void> send(String token) async {
        try {
          await Api.call('POST', '/devices', {'token': token, 'platform': 'android'});
          pushStatus.value = 'Push messages are ON for this phone.';
        } catch (e) {
          pushStatus.value = 'Got a push address but the server refused it: $e';
        }
      }

      step = 'getting the push address';
      final token = await messaging.getToken();
      if (token == null) {
        pushStatus.value = 'Firebase gave no push address.';
      } else {
        step = 'saving the push address';
        await send(token);
      }
      messaging.onTokenRefresh.listen(send);
      FirebaseMessaging.onMessage.listen((m) {
        final n = m.notification;
        if (n != null) {
          final line = '${DateTime.now().toIso8601String().substring(0, 16).replaceAll('T', ' ')}  ${n.title ?? ''} ${n.body ?? ''}'.trim();
          inbox.value = [line, ...inbox.value].take(30).toList();
        }
        if (n != null && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('${n.title ?? ''} ${n.body ?? ''}'.trim())));
        }
      });
    } catch (e) {
      final text = e.toString();
      pushStatus.value = 'Push problem while $step: ${text.length > 300 ? text.substring(0, 300) : text}';
    }
  }

  void goTab(int t) {
    setState(() {
      tab = t;
      visited.add(t);
    });
  }

  Widget screen(int i) {
    if (!visited.contains(i)) return const SizedBox.shrink();
    switch (i) {
      case 0:
        return HomeTab(active: tab == 0, onGo: goTab);
      case 1:
        return const StudioScreen();
      case 2:
        return GoLiveScreen(active: tab == 2);
      case 3:
        return AnalyticsScreen(active: tab == 3);
      default:
        return AccountScreen(onSignOut: widget.onSignOut);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: tab == 0
              ? const Row(children: [ScreamerMark(size: 28), SizedBox(width: 10), Text('Screamer')])
              : Text(const ['Home', 'Studio', 'Go Live', 'Insights', 'Profile'][tab]),
          actions: [
            if (tab == 0)
              ValueListenableBuilder<List<String>>(
                valueListenable: inbox,
                builder: (context, items, _) => IconButton(
                  tooltip: 'Notifications',
                  onPressed: () => showScreamerSheet<void>(
                    context,
                    Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text('Notifications', style: Theme.of(context).textTheme.titleMedium),
                      const SizedBox(height: 8),
                      if (items.isEmpty) const Text('Nothing new.'),
                      for (final x in items) Padding(padding: const EdgeInsets.only(bottom: 8), child: Text(x)),
                    ]),
                  ),
                  icon: Badge(isLabelVisible: items.isNotEmpty, label: Text('${items.length}'), child: const Icon(Icons.notifications_none)),
                ),
              ),
          ],
        ),
        body: IndexedStack(index: tab, children: [for (var i = 0; i < 5; i++) screen(i)]),
        bottomNavigationBar: ScreamerNavigation(index: tab, onTap: goTab),
      );
}

class PlatformsScreen extends StatefulWidget {
  const PlatformsScreen({super.key});
  @override
  State<PlatformsScreen> createState() => _PlatformsScreenState();
}

class _PlatformsScreenState extends State<PlatformsScreen> {
  Set<String> connected = {};
  Map<String, String> savedUrls = {}; // the server address we saved for each platform (never the key)
  bool rumbleStats = false; // Rumble Live Stream API URL saved on the server (never shown)
  bool kickStats = false; // signed in to Kick, so live status and viewers can be read
  String? error;

  @override
  void initState() {
    super.initState();
    refresh();
  }

  Future<void> refresh() async {
    try {
      final r = await Api.call('GET', '/platforms');
      final raw = r['platforms'] as List;
      // A platform counts as ready to go live only when it has a stream key (Kick sign-in alone is not enough).
      final list = raw.where((p) => !(p is Map && p['hasStreamKey'] == false)).map((p) => p is Map ? p['platform'].toString() : p.toString());
      final urls = <String, String>{};
      for (final p in raw) {
        if (p is Map && p['rtmpUrl'] != null && p['rtmpUrl'].toString().isNotEmpty) {
          urls[p['platform'].toString()] = p['rtmpUrl'].toString();
        }
      }
      var rs = false;
      try {
        final st = await Api.call('GET', '/api/rumble/status');
        rs = st['connected'] == true;
      } catch (_) {}
      var ks = false;
      try {
        final st = await Api.call('GET', '/api/kick/status');
        ks = st['connected'] == true;
      } catch (_) {}
      setState(() {
        connected = list.toSet();
        savedUrls = urls;
        rumbleStats = rs;
        kickStats = ks;
        error = null;
      });
    } catch (e) {
      setState(() => error = e.toString());
    }
  }

  // Signs in with Google, asks for permission to read the YouTube stream key,
  // and lets the server fetch the key. Returns true when it worked.
  Future<bool> connectYouTube() async {
    try {
      if (googleWebClientId.isEmpty) throw ApiError('This build has no Google client ID yet.');
      final g = GoogleSignIn(
        scopes: ['email', 'https://www.googleapis.com/auth/youtube'],
        serverClientId: googleWebClientId,
        forceCodeForRefreshToken: true,
      );
      await g.signOut();
      final account = await g.signIn();
      if (account == null) throw ApiError('YouTube sign in was cancelled.');
      final code = account.serverAuthCode;
      if (code == null) throw ApiError('Google did not give a YouTube code. Please try again.');
      await Api.call('POST', '/platforms/youtube/connect', {'serverAuthCode': code});
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('YouTube connected.')));
      return true;
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString())));
      return false;
    }
  }

  // Twitch and Facebook sign in through the browser. The server gives us the link.
  Future<bool> connectInBrowser(String name) async {
    try {
      final r = await Api.call('POST', '/platforms/$name/oauth-url');
      final link = r['url']?.toString();
      if (link == null) throw ApiError('The server did not give a sign-in link.');
      await launchUrl(Uri.parse(link), mode: LaunchMode.externalApplication);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Finish signing in to $name in your browser, then come back and pull down to refresh.')));
      }
      return true;
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString())));
      return false;
    }
  }

  // Takes the Rumble Live Stream API URL from the clipboard and gives it to the server (stored encrypted).
  // The URL contains the stream key, so it never goes on screen, and the clipboard is emptied afterwards.
  Future<bool> pasteRumbleApi() async {
    try {
      final clip = await Clipboard.getData('text/plain');
      final text = (clip?.text ?? '').trim();
      if (text.isEmpty) throw ApiError('Nothing is copied yet. On Rumble, tap the copy icon next to the API URL first.');
      if (!text.startsWith('https://') || !text.contains('rumble.com')) {
        throw ApiError('What you copied does not look like the Rumble Live Stream API URL. Copy it again from rumble.com/account/livestream-api.');
      }
      final r = await Api.call('PUT', '/api/rumble/api-url', {'url': text});
      try {
        await Clipboard.setData(const ClipboardData(text: ''));
      } catch (_) {}
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(r['live'] == true ? 'Rumble stats connected. You are live on Rumble right now.' : 'Rumble stats connected. You are not live on Rumble at the moment.')));
      }
      return true;
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(shortText(friendly(e), 200))));
      return false;
    }
  }

  Future<void> edit(String name) async {
    final url = TextEditingController(text: savedUrls[name] ?? platformDefaultUrls[name] ?? '');
    final key = TextEditingController();
    final hasSavedKey = connected.contains(name);
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('Connect $name'),
        content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(platformTips[name] ?? '', style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: 8),
          if (name == 'youtube') ...[
            FilledButton.tonal(
                onPressed: () async {
                  final done = await connectYouTube();
                  if (done && c.mounted) Navigator.pop(c, true);
                },
                child: const Text('Connect automatically')),
            const SizedBox(height: 8),
            const Text('Or paste the key by hand:'),
          ],
          if (name == 'twitch' || name == 'facebook') ...[
            FilledButton.tonal(
                onPressed: () async {
                  final done = await connectInBrowser(name);
                  if (done && c.mounted) Navigator.pop(c, true);
                },
                child: const Text('Connect automatically')),
            const SizedBox(height: 8),
            const Text('Or paste the key by hand:'),
          ],
          if (name == 'kick') ...[
            Text(
              kickStats
                  ? 'Kick stats are ON: live status and viewers show inside Screamer.'
                  : 'Optional: see Kick live status and viewers inside Screamer. Tap the button, sign in to Kick, tap Allow access, then come back and pull down to refresh.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            FilledButton.tonal(
              onPressed: () async {
                final done = await connectInBrowser('kick');
                if (done && c.mounted) Navigator.pop(c, true);
              },
              child: Text(kickStats ? 'Sign in to Kick again' : 'Connect Kick stats'),
            ),
            if (kickStats)
              TextButton(
                onPressed: () async {
                  try {
                    await Api.call('DELETE', '/api/kick/connection');
                  } catch (_) {}
                  if (c.mounted) Navigator.pop(c, true);
                },
                child: const Text('Turn Kick stats off'),
              ),
            const SizedBox(height: 8),
            const Text('Stream key for going live:'),
          ],
          if (name == 'rumble') ...[
            Text(
              rumbleStats
                  ? 'Rumble stats are ON: live status, viewers and chat show inside Screamer.'
                  : 'Optional: see Rumble viewers and chat inside Screamer. On rumble.com/account/livestream-api tap Generate API key, tap the copy icon, then come back and tap the button below. Never share that URL with anyone.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            FilledButton.tonal(
              onPressed: () async {
                final done = await pasteRumbleApi();
                if (done && c.mounted) Navigator.pop(c, true);
              },
              child: Text(rumbleStats ? 'Paste a new API URL' : 'Paste API URL from clipboard'),
            ),
            if (rumbleStats)
              TextButton(
                onPressed: () async {
                  try {
                    await Api.call('DELETE', '/api/rumble/api-url');
                  } catch (_) {}
                  if (c.mounted) Navigator.pop(c, true);
                },
                child: const Text('Turn Rumble stats off'),
              ),
            const SizedBox(height: 8),
            const Text('Stream key for going live:'),
          ],
          TextField(controller: url, decoration: const InputDecoration(labelText: 'Server URL (rtmp:// or rtmps://)')),
          TextField(
              controller: key,
              obscureText: true,
              decoration: InputDecoration(
                  labelText: 'Stream key',
                  helperMaxLines: 3,
                  helperText: hasSavedKey ? 'A key is already saved. Leave this empty to keep it, or paste a new one.' : null)),
        ])),
        actions: [
          if (connected.contains(name))
            TextButton(
                onPressed: () async {
                  await Api.call('DELETE', '/platforms/$name');
                  if (c.mounted) Navigator.pop(c, true);
                },
                child: const Text('Remove')),
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
          FilledButton(
              onPressed: () async {
                try {
                  if (key.text.trim().isEmpty && !hasSavedKey) {
                    throw ApiError('Paste your stream key first.');
                  }
                  await Api.call('PUT', '/platforms/$name', {'rtmpUrl': url.text.trim(), 'streamKey': key.text.trim()});
                  if (c.mounted) Navigator.pop(c, true);
                } catch (e) {
                  if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString())));
                }
              },
              child: const Text('Save')),
        ],
      ),
    );
    if (ok == true) refresh();
  }

  Widget platformCard(String n) {
    final on = connected.contains(n);
    final stats = (n == 'rumble' && rumbleStats) || (n == 'kick' && kickStats);
    String status;
    Color color;
    if (on) {
      status = stats ? 'Connected, stats on' : 'Connected';
      color = const Color(0xFF32D296);
    } else if (n == 'kick' && kickStats) {
      status = 'Stats on. Add your stream key to go live';
      color = const Color(0xFFF5BB55);
    } else {
      status = 'Not connected';
      color = Theme.of(context).colorScheme.onSurfaceVariant;
    }
    const notes = {
      'x': 'Usually needs an X Premium subscription.',
      'instagram': 'Usually needs 1,000 followers.',
      'tiktok': 'Needs TikTok LIVE access. Then paste the server URL and key.',
      'linkedin': 'Needs LinkedIn live approval.',
    };
    return PlatformCard(name: n, status: status, color: color, connected: on, onTap: () => edit(n), note: on ? null : notes[n]);
  }

  @override
  Widget build(BuildContext context) {
    final ready = platformNames.where((n) => connected.contains(n)).toList();
    final more = platformNames.where((n) => !connected.contains(n)).toList();
    return RefreshIndicator(
      onRefresh: refresh,
      child: ListView(physics: const AlwaysScrollableScrollPhysics(), padding: const EdgeInsets.only(bottom: 24), children: [
        if (error != null) Padding(padding: const EdgeInsets.all(16), child: Text(error!, style: const TextStyle(color: Colors.red))),
        SectionHeader('Ready to stream', trailing: '${ready.length} of ${platformNames.length}'),
        if (ready.isEmpty) const EmptyState(icon: Icons.link_off, title: 'Nothing connected yet', text: 'Connect a platform below to go live on it.'),
        for (final n in ready) platformCard(n),
        const SectionHeader('Add a platform'),
        for (final n in more) platformCard(n),
      ]),
    );
  }
}

class GoLiveScreen extends StatefulWidget {
  final bool active;
  const GoLiveScreen({super.key, this.active = true});
  @override
  State<GoLiveScreen> createState() => _GoLiveScreenState();
}

class _GoLiveScreenState extends State<GoLiveScreen> with WidgetsBindingObserver {
  ApiVideoLiveStreamController? cam;
  Set<String> connected = {};
  final Set<String> selected = {};
  String? sessionId;
  String? message;
  bool live = false;
  bool busy = false;
  bool localMode = false; // free relay on this phone, using Termux
  Timer? poll;
  String liveStatus = '';
  Map<String, String> statuses = {};
  Timer? clock;
  Timer? statsTimer;
  int seconds = 0;
  Map<String, dynamic> liveStats = {};
  bool restored = false;
  bool userStopped = false;
  bool reconnecting = false;
  String? lastKey;
  String? lastUrl;
  int slowChecks = 0;
  int failedChecks = 0;
  int errorsAtStart = 0;
  List<Map<String, dynamic>> streamLog = [];
  final titleCtl = TextEditingController();
  List<Map<String, dynamic>> templates = [];
  int kbps = 1500;
  String shape = 'wide'; // 'wide' (landscape) or 'tall' (portrait)
  String ytPrivacy = 'public'; // public, unlisted or private (used when Screamer creates the YouTube broadcast)
  String? privacyOverride; // the 60 second test always uses unlisted
  Timer? testTimer;
  int liveStartMs = 0;
  bool ytAlertSent = false;

  static const tallPlatforms = {'tiktok', 'instagram'};
  static const widePlatforms = {'youtube', 'twitch', 'kick', 'rumble', 'x'};

  // Locks the phone to the chosen shape while this tab is open.
  void applyOrientation() {
    try {
      if (!widget.active) {
        SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
      } else if (shape == 'tall') {
        SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
      } else {
        SystemChrome.setPreferredOrientations([DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]);
      }
    } catch (_) {}
  }

  void setShape(String v) {
    AppPrefs.write('shape', v);
    setState(() => shape = v);
    applyOrientation();
  }

  // If every chosen platform prefers the same shape, switch to it.
  void autoShape() {
    if (live) return;
    final tall = selected.where(tallPlatforms.contains).length;
    final wide = selected.where(widePlatforms.contains).length;
    if (tall > 0 && wide == 0 && shape != 'tall') setShape('tall');
    if (wide > 0 && tall == 0 && shape != 'wide') setShape('wide');
  }

  String? get shapeAdvice {
    final tall = selected.where(tallPlatforms.contains).length;
    final wide = selected.where(widePlatforms.contains).length;
    if (tall > 0 && wide > 0) {
      return 'TikTok and Instagram prefer TALL video. YouTube, Twitch, Kick, Rumble and X prefer WIDE. Pick one shape for this stream, or go live twice.';
    }
    if (tall > 0 && shape != 'tall') return 'Your platforms work best with TALL video.';
    if (wide > 0 && shape != 'wide') return 'Your platforms work best with WIDE video.';
    return null;
  }

  List get livePlatforms => (liveStats['platforms'] as List?) ?? [];

  // YouTube and Rumble report real likes. Twitch has no like button, so new followers count instead. Kick reports
  // new follows and subscriptions as events. Kicks gifted are not added, they are money, not a head count.
  int get likesAndFollows {
    var t = ((liveStats['totalLikes'] as num?) ?? 0).toInt();
    for (final p in livePlatforms) {
      final name = '${p['name']}';
      final sup = p['support'];
      if (sup is Map) t += (((sup['follows'] as num?) ?? 0) + ((sup['subs'] as num?) ?? 0)).toInt();
      final f = p['followers'];
      final base = followBase[name];
      if (f is num && base != null && f.toInt() > base) t += f.toInt() - base;
    }
    return t;
  }

  // Timer and viewer numbers while live.
  void startLiveExtras() {
    seconds = 0;
    liveStats = {};
    logEvent('LIVE started. platforms=${selected.join(',')} local=$localMode');
    errorsAtStart = errorCounter;
    slowChecks = 0;
    failedChecks = 0;
    debugState['selected'] = selected.join(',');
    debugState['localMode'] = '$localMode';
    liveStartMs = DateTime.now().millisecondsSinceEpoch;
    ytAlertSent = false;
    keepAlive(true);
    buzz(strong: true);
    capWarned = false;
    peakViewers = 0;
    mutedSeconds = 0;
    statMs.clear();
    viewerHistory.clear();
    cleanView = false;
    saverOn = false;
    showMore = false;
    showViewers = false;
    moments.clear();
    pinnedText = null;
    pinnedAuthor = null;
    milestoneText = null;
    lastMilestone = 0;
    liveChat.clear();
    commentsSeen = 0;
    followBase.clear();
    questions.clear();
    pollOn = false;
    gaOn = false;
    gaWinner = null;
    gaEntries.clear();
    pollVoted.clear();
    chatNext = 0;
    chatPrimed = false;
    chatTimer?.cancel();
    chatTimer = Timer.periodic(const Duration(seconds: 5), (_) => fetchChat());
    fetchChat();
    // Remember that we are live. If Android kills the app, the next start offers to stop it.
    AppPrefs.write('liveSession', jsonEncode({'sid': sessionId, 'at': DateTime.now().toIso8601String(), 'platforms': selected.join(','), 'local': localMode}));
    if (!testRunning && selected.contains('youtube') && titleCtl.text.contains('{n}')) {
      episode++;
      AppPrefs.write('episode', '$episode');
    }
    autoStopTimer?.cancel();
    if (autoStopMin > 0) {
      autoStopTimer = Timer(Duration(minutes: autoStopMin), () {
        if (live && mounted && !busy) {
          logEvent('Auto-stop: $autoStopMin minutes reached');
          stop();
        }
      });
    }
    try {
      WakelockPlus.enable();
    } catch (_) {}
    AppPrefs.read('quality').then((q) {
      kbps = q == 'low' ? 800 : (q == 'high' ? 3000 : 1500);
    });
    clock?.cancel();
    statsTimer?.cancel();
    clock = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() => seconds++);
      tickChecks();
    });
    statsTimer = Timer.periodic(const Duration(seconds: 15), (_) => fetchStats());
    fetchStats();
  }

  void stopLiveExtras({bool keepMark = false}) {
    simulate.value = '';
    chatTimer?.cancel();
    if (!keepMark) AppPrefs.remove('liveSession');
    autoStopTimer?.cancel();
    clock?.cancel();
    statsTimer?.cancel();
    keepAlive(false);
    try {
      WakelockPlus.disable();
    } catch (_) {}
  }

  // Rough data used so far: video + sound, once for each copy this phone uploads.
  double get dataMb {
    final copies = localMode ? (selected.isEmpty ? 1 : selected.length) : 1;
    return (kbps + 128) * 1000 / 8 * seconds * copies / 1000000;
  }

  String get dataUsed {
    final mb = dataMb;
    return mb >= 1000 ? '${(mb / 1000).toStringAsFixed(2)} GB' : '${mb.toStringAsFixed(0)} MB';
  }

  String get dataPerMinute {
    final copies = localMode ? (selected.isEmpty ? 1 : selected.length) : 1;
    final mb = (kbps + 128) * 1000 / 8 * 60 * copies / 1000000;
    return mb.toStringAsFixed(1);
  }

  // True when the last few checks to our server were slow or failed. This is a rough sign, not a measurement.
  bool get weakNetwork => slowChecks >= 2 || failedChecks >= 2 || (live && simulate.value == 'weak');

  String? get shareUrl {
    for (final p in livePlatforms) {
      if (p is Map && p['url'] != null) return p['url'].toString();
    }
    return null;
  }

  // True when YouTube says it is NOT receiving our video, after the first 45 seconds (it needs time to start).
  bool get ytDown {
    if (live && simulate.value == 'ytdown') return true;
    if (!live || seconds < 45 || reconnecting) return false;
    if (!selected.contains('youtube')) return false;
    for (final p in livePlatforms) {
      if (p is Map && p['name'] == 'youtube') {
        final ing = p['ingest'];
        return ing is Map && ing['stream'] != null && ing['stream'] != 'active';
      }
    }
    return false;
  }

  Future<void> shareWhatsApp() async {
    final u = shareUrl;
    if (u == null) return;
    try {
      final ok = await launchUrl(Uri.parse('https://wa.me/?text=${Uri.encodeComponent('I am live now: $u')}'), mode: LaunchMode.externalApplication);
      if (!ok && mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not open WhatsApp.')));
    } catch (e) {
      logEvent('WhatsApp share failed: ${shortText(e, 120)}');
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not open WhatsApp.')));
    }
  }

  // A 60 second practice run: YouTube only, Unlisted, stops by itself.
  Future<void> runTest() async {
    if (live || busy) return;
    if (!connected.contains('youtube')) {
      setState(() => message = 'Connect YouTube first (Platforms tab).');
      return;
    }
    setState(() {
      selected
        ..clear()
        ..add('youtube');
      privacyOverride = 'unlisted';
    });
    testRunning = true;
    await goLive();
    if (!live) testRunning = false;
    if (live) {
      testTimer?.cancel();
      testTimer = Timer(const Duration(seconds: 60), () {
        if (live && mounted) stop();
      });
      if (mounted) setState(() => message = 'Test stream: it stops by itself after 60 seconds.');
    }
  }

  Future<void> fetchStats() async {
    try {
      final sw = Stopwatch()..start();
      final r = await Api.call('GET', '/api/live/stats?since=${DateTime.now().millisecondsSinceEpoch - seconds * 1000}');
      failedChecks = 0;
      slowChecks = sw.elapsedMilliseconds > 3000 ? slowChecks + 1 : 0;
      statMs.add(sw.elapsedMilliseconds);
      if (statMs.length > 20) statMs.removeAt(0);
      debugState['apiMsLast'] = '${sw.elapsedMilliseconds}';
      for (final p in (r['platforms'] as List?) ?? []) {
        final f = p['followers'];
        if (f is num && !followBase.containsKey('${p['name']}')) followBase['${p['name']}'] = f.toInt();
      }
      final tv = r['totalViewers'];
      final tvn = tv is num ? tv.toInt() : (int.tryParse('$tv') ?? 0);
      if (tvn > peakViewers) peakViewers = tvn;
      checkMilestone(tvn);
      viewerHistory.add(tvn);
      if (viewerHistory.length > 240) viewerHistory.removeAt(0);
      debugState['lastStats'] = shortText(jsonEncode(r['platforms'] ?? []), 300);
      if (mounted && live) {
        setState(() => liveStats = r);
        final down = ytDown;
        if (down != ytAlertSent) {
          ytAlertSent = down;
          if (down) buzz(strong: true);
          logEvent(down ? 'ALERT: YouTube is not receiving video' : 'YouTube is receiving video again');
          keepAlive(true, text: down ? 'YouTube is not receiving your video. Open Screamer.' : null);
        }
      }
    } catch (e) {
      failedChecks++;
      logEvent('Live stats check failed: ${shortText(e, 120)}');
      if (mounted && live) setState(() {});
    }
  }

  // Keeps the camera and the stream running while you use other apps (an Android "foreground service"
  // with a notification). Any problem is ignored, so a phone that refuses it still streams as before.
  static const keepAliveChannel = MethodChannel('screamer/keepalive');
  Future<void> keepAlive(bool on, {String? text}) async {
    try {
      final r = await keepAliveChannel.invokeMethod(on ? 'start' : 'stop', on ? {'startedAt': liveStartMs, 'text': text} : null);
      logEvent('Keep-alive service ${on ? 'start' : 'stop'}: answered $r');
      debugState['keepAlive'] = on ? 'started (answer: $r)' : 'stopped';
    } catch (e) {
      logEvent('Keep-alive service ${on ? 'start' : 'stop'} FAILED: ${shortText(e, 160)}');
      debugState['keepAlive'] = 'failed: ${shortText(e, 100)}';
    }
  }

  // Starts the camera stream. The camera is sometimes not ready the first moment, so wait a little
  // and try again up to 3 times before giving up.
  Future<void> startCamera(String streamKey, String url) async {
    Object? last;
    for (var i = 0; i < 3; i++) {
      try {
        await Future.delayed(Duration(milliseconds: i == 0 ? 400 : 1200));
        await cam!.startStreaming(streamKey: streamKey, url: url);
        lastKey = streamKey;
        lastUrl = url;
        logEvent('Camera started streaming (try ${i + 1})');
        return;
      } catch (e) {
        last = e;
        logEvent('Camera start try ${i + 1} failed: ${shortText(e, 160)}');
        try {
          await cam!.stopStreaming();
        } catch (_) {}
        try {
          await (cam as dynamic).startPreview();
        } catch (_) {}
      }
    }
    throw ApiError('The camera could not start (${last ?? 'unknown'}). If this keeps happening, restart the phone and try again.');
  }

  // After a drop, try to start again 3 times, 5 seconds apart (the server holds the stream for 30 seconds).
  // Whether Android lets the camera restart after a drop is unproven: the log shows what happened.
  Future<void> reconnect() async {
    reconnecting = true;
    logEvent('Reconnect: started');
    if (mounted) setState(() => message = 'Connection lost. Trying to reconnect...');
    for (var i = 1; i <= 3; i++) {
      await Future.delayed(const Duration(seconds: 5));
      if (!mounted || userStopped) break;
      try {
        try {
          await cam!.stopStreaming();
        } catch (_) {}
        await cam!.startStreaming(streamKey: lastKey!, url: lastUrl!);
        logEvent('Reconnect: worked on try $i');
        if (mounted) setState(() => message = null);
        reconnecting = false;
        return;
      } catch (e) {
        logEvent('Reconnect: try $i failed: ${shortText(e, 140)}');
      }
    }
    reconnecting = false;
    poll?.cancel();
    stopLiveExtras();
    buzz(strong: true);
    if (mounted) {
      setState(() {
        live = false;
        message = 'Could not reconnect after 3 tries. The stream has stopped.';
      });
    }
  }

  // Checks everything we can before going live, so you do not waste data on a broken start.
  // Returns a plain-words problem, or null when all is fine.
  Future<String?> preflight() async {
    if (selected.isEmpty) return 'Pick at least one platform.';
    if (cam == null) return 'The camera is not ready yet. Wait a moment and try again.';
    final sw = Stopwatch()..start();
    try {
      final r = await http.get(Uri.parse('$apiBase/health')).timeout(const Duration(seconds: 15));
      if (r.statusCode != 200) return 'The Screamer server is not answering (${r.statusCode}). Try again in a minute.';
    } catch (_) {
      return 'No internet, or the Screamer server is asleep. Check your data and try again.';
    }
    logEvent('Pre-flight: server answered in ${sw.elapsedMilliseconds} ms');
    debugState['preflightMs'] = '${sw.elapsedMilliseconds}';
    if (sw.elapsedMilliseconds > 4000) slowChecks = 2; // warn from the start
    return null;
  }

  Future<void> showSummary(int secs, String data, List<String> platforms, int errors, {int peak = 0, List<int> history = const [], List<int> marks = const []}) async {
    if (!mounted) return;
    // After the 60 second test there is no "Go live again": that would start a PUBLIC stream by mistake.
    final wasTest = testRunning;
    testRunning = false;
    final again = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Stream finished'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Length: ${fmtDuration(secs)}\nData used: about $data\nPlatforms: ${platforms.isEmpty ? '-' : platforms.join(', ')}\nProblems noticed: $errors${peak > 0 ? '\nMost watching at once: $peak (YouTube, Twitch and Rumble only)' : ''}'),
          if (history.length >= 2) ...[
            const SizedBox(height: 12),
            const Text('Viewers over time', style: TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            SizedBox(height: 60, width: double.infinity, child: CustomPaint(painter: SparkPainter(history, brandRed))),
          ],
          if (marks.isNotEmpty) ...[
            const SizedBox(height: 12),
            const Text('Moments you marked', style: TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            Text(marks.map((x) => fmtDuration(x)).join('   ')),
          ],
        ]),
        actions: [
          TextButton(
            onPressed: () async {
              final link = shareUrl;
              await Clipboard.setData(ClipboardData(text: 'I was live for ${fmtDuration(secs)} on ${platforms.isEmpty ? '-' : platforms.join(', ')}.${link != null ? '\nLink: $link' : ''}'));
              if (c.mounted) Navigator.pop(c, false);
              if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Summary copied.')));
            },
            child: const Text('Copy summary'),
          ),
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('OK')),
          if (!wasTest && platforms.isNotEmpty) FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Go live again')),
        ],
      ),
    );
    if (again == true && mounted && !live && !busy) {
      await Future.delayed(const Duration(milliseconds: 400));
      if (mounted && !live && !busy) goLive();
    }
  }

  // Applies the video quality chosen in Account. Any problem is ignored.
  Future<void> applyQuality() async {
    try {
      await (cam as dynamic).setVideoConfig(await AppPrefs.videoConfig());
    } catch (_) {}
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    init();
    loadLog();
    loadTemplates();
    loadChoices();
    WidgetsBinding.instance.addPostFrameCallback((_) => checkLeftover());
    AppPrefs.read('ytTitle').then((t) {
      if (t != null && mounted) titleCtl.text = t;
    });
    AppPrefs.read('ytPrivacy').then((v) {
      if ((v == 'public' || v == 'unlisted' || v == 'private') && mounted) setState(() => ytPrivacy = v!);
    });
  }

  // Every stream is remembered on this phone (the server does not record Local mode streams).
  Future<void> loadLog() async {
    try {
      final raw = await AppPrefs.read('streamLog');
      if (raw == null || raw.isEmpty) return;
      final list = (jsonDecode(raw) as List).map((e) => Map<String, dynamic>.from(e as Map)).toList();
      if (mounted) setState(() => streamLog = list);
    } catch (_) {}
  }

  Future<void> recordStream(int secs, double mb, List<String> platforms, int errors, {int peak = 0}) async {
    if (secs < 10) return; // ignore accidental taps
    streamLog.add({'at': DateTime.now().toIso8601String(), 'secs': secs, 'mb': mb, 'platforms': platforms, 'errors': errors, 'peak': peak});
    if (streamLog.length > 200) streamLog.removeRange(0, streamLog.length - 200);
    await AppPrefs.write('streamLog', jsonEncode(streamLog));
    if (mounted) setState(() {});
  }

  // Saved setups: a name plus the platforms, shape and Local mode you picked.
  Future<void> loadTemplates() async {
    try {
      final raw = await AppPrefs.read('templates');
      if (raw == null || raw.isEmpty) return;
      final list = (jsonDecode(raw) as List).map((e) => Map<String, dynamic>.from(e as Map)).toList();
      if (mounted) setState(() => templates = list);
    } catch (_) {}
  }

  Future<void> saveTemplates() async => AppPrefs.write('templates', jsonEncode(templates));

  Future<void> saveSetup() async {
    if (selected.isEmpty) return setState(() => message = 'Pick the platforms first, then save the setup.');
    final ctl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Save this setup'),
        content: TextField(controller: ctl, maxLength: 20, decoration: const InputDecoration(hintText: 'Name, for example Friday show')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(c, ctl.text.trim()), child: const Text('Save')),
        ],
      ),
    );
    if (name == null || name.isEmpty) return;
    templates.removeWhere((t) => t['name'] == name);
    templates.add({'name': name, 'platforms': selected.toList(), 'shape': shape, 'local': localMode, 'title': titleCtl.text});
    await saveTemplates();
    if (mounted) setState(() {});
  }

  void applySetup(Map<String, dynamic> t) {
    if (live) return;
    final names = ((t['platforms'] as List?) ?? []).map((e) => e.toString()).where(connected.contains);
    setState(() {
      selected
        ..clear()
        ..addAll(names);
      localMode = t['local'] == true;
      titleCtl.text = '${t['title'] ?? ''}';
    });
    AppPrefs.write('local', localMode ? '1' : '0');
    if (t['shape'] == 'tall' || t['shape'] == 'wide') setShape(t['shape'].toString());
  }

  Future<void> deleteSetup(Map<String, dynamic> t) async {
    templates.remove(t);
    await saveTemplates();
    if (mounted) setState(() {});
  }

  // Records when the app goes to the background and comes back, so we can see why video stops.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    logEvent('App is now: ${state.name} (live=$live)');
    debugState['lastLifecycle'] = state.name;
    if (state == AppLifecycleState.resumed && live) {
      logEvent('Back in the app while live. Camera object present: ${cam != null}');
    }
  }

  @override
  void didUpdateWidget(GoLiveScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Coming back to this tab: pick up platforms connected meanwhile.
    if (widget.active && !oldWidget.active && !live) loadConnected();
    if (widget.active != oldWidget.active) applyOrientation();
  }

  Future<void> loadConnected() async {
    try {
      final r = await Api.call('GET', '/platforms');
      final names = (r['platforms'] as List).where((p) => !(p is Map && p['hasStreamKey'] == false)).map((p) => p is Map ? p['platform'].toString() : p.toString()).toSet();
      if (!mounted) return;
      setState(() {
        connected = names;
        selected.removeWhere((n) => !names.contains(n));
      });
      if (!restored) {
        restored = true;
        localMode = (await AppPrefs.read('local')) == '1';
        final savedShape = await AppPrefs.read('shape');
        if (savedShape == 'tall' || savedShape == 'wide') shape = savedShape!;
        if (mounted) setState(() {});
        applyOrientation();
        final last = await AppPrefs.read('last');
        if (last != null && mounted && selected.isEmpty) {
          setState(() => selected.addAll(last.split(',').where((n) => names.contains(n))));
        }
      }
    } catch (_) {}
  }

  void startPolling() {
    poll?.cancel();
    poll = Timer.periodic(const Duration(seconds: 4), (_) => checkStatus());
  }

  // Asks the server how each platform is doing and stops if the server says the stream is over.
  Future<void> checkStatus() async {
    if (sessionId == null || !live) return;
    try {
      final r = await Api.call('GET', '/api/stream/status?sessionId=$sessionId');
      final list = (r['destinations'] as List?) ?? [];
      if (!mounted) return;
      setState(() {
        liveStatus = r['status']?.toString() ?? '';
        statuses = {for (final d in list) d['name'].toString(): d['status'].toString()};
      });
      if (r['status'] == 'ended' || r['status'] == 'failed') {
        poll?.cancel();
        stopLiveExtras();
        try {
          await cam?.stopStreaming();
        } catch (e) {
          logEvent('Camera stop (after server ended) failed: ${shortText(e, 160)}');
        }
        if (mounted) {
          setState(() {
            live = false;
            message = 'The stream ended (${r['stopReason'] ?? 'stopped'}).';
          });
        }
      }
    } catch (_) {}
  }

  Future<void> init() async {
    try {
      final perms = await [Permission.camera, Permission.microphone].request();
      if (perms.values.any((p) => !p.isGranted)) throw ApiError('Camera and microphone permission are needed.');
      try {
        await Permission.notification.request(); // lets Android show the "Screamer is live" notice
      } catch (_) {}
      await loadConnected();
      try {
        final f = await Api.call('GET', '/api/flags');
        debugState['flags'] = '${f['flags']}';
      } catch (_) {}
      final videoConfig = await AppPrefs.videoConfig();
      final audioConfig = await AppPrefs.audioConfig();
      logEvent('Sound mode: ${(await AppPrefs.read('sound')) ?? 'standard'}');
      final c = ApiVideoLiveStreamController(
        initialAudioConfig: audioConfig,
        initialVideoConfig: videoConfig,
        onConnectionFailed: (e) {
          logEvent('Camera: connection failed: ${shortText(e, 160)}');
          if (mounted) setState(() => message = 'Connection failed: ${shortText(e)}');
        },
        onDisconnection: () {
          logEvent('Camera: disconnected (live was $live, user stopped: $userStopped)');
          if (live && !userStopped && !reconnecting && lastKey != null) {
            reconnect();
            return;
          }
          stopLiveExtras();
          if (mounted) setState(() => live = false);
        },
        onError: (e) {
          logEvent('Camera error: ${shortText(e, 200)}');
          if (mounted) setState(() => message = 'Error: ${shortText(e)}');
        },
      );
      await c.initialize();
      setState(() => cam = c);
    } catch (e) {
      setState(() => message = e.toString());
    }
  }

  // Local mode: no relay server. The server gives a one-time code, you paste one command into Termux,
  // and then the app sends the video to Termux on this same phone, which passes it on to every platform.
  Future<void> goLiveLocal() async {
    final r = await Api.call('POST', '/api/stream/local', {'platforms': selected.toList()});
    final command = r['command'] as String;
    final ingest = r['ingestUrl'] as String;
    if (!mounted) return;
    // Asks our server every 3 seconds whether Termux has picked up the code. This does not touch the video port.
    final code = '${r['code'] ?? ''}';
    final ready = ValueNotifier<String>('waiting');
    Future<void> check() async {
      if (code.isEmpty) return;
      try {
        final st = await Api.call('GET', '/api/stream/local/status?code=${Uri.encodeQueryComponent(code)}');
        if (ready.value != '${st['state']}') logEvent('Termux status: ${st['state']}');
        ready.value = '${st['state']}';
      } catch (_) {}
    }

    final watch = Timer.periodic(const Duration(seconds: 3), (_) => check());
    final go = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        title: const Text('Local mode'),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('1. Tap Copy command.\n2. Open Termux, paste, press Enter.\n3. Come back here. When it says "Termux is ready", tap START.'),
            const SizedBox(height: 12),
            SelectableText(command, style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
            const SizedBox(height: 12),
            ValueListenableBuilder<String>(
              valueListenable: ready,
              builder: (c, v, _) => Row(children: [
                Icon(v == 'ready' ? Icons.check_circle : Icons.hourglass_top, size: 18, color: v == 'ready' ? Colors.green : Colors.orange),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    v == 'ready'
                        ? 'Termux is ready. Tap START.'
                        : v == 'waiting'
                            ? 'Waiting for Termux. Paste the command there and press Enter.'
                            : 'Cannot tell. If Termux says "Ready", tap START.',
                    style: TextStyle(color: v == 'ready' ? Colors.green : null),
                  ),
                ),
              ]),
            ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Clipboard.setData(ClipboardData(text: command)), child: const Text('Copy command')),
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
          ValueListenableBuilder<String>(
            valueListenable: ready,
            builder: (c, v, _) => FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(v == 'ready' ? 'START' : 'START anyway')),
          ),
        ],
      ),
    );
    watch.cancel();
    logEvent('Local dialog closed: start=${go == true}, termux=${ready.value}');
    if (go != true) return;
    final i = ingest.lastIndexOf('/');
    sessionId = null; // no relay session: the phone is the relay
    await applyQuality();
    await startCamera(ingest.substring(i + 1), ingest.substring(0, i));
    debugState['timeToLiveMs'] = '${startSw?.elapsedMilliseconds}';
    setState(() => live = true);
    startLiveExtras();
  }

  Future<void> goLive() async {
    if (selected.isEmpty) return setState(() => message = 'Pick at least one platform.');
    if (!await runChecklist()) return;
    if (!mounted) return;
    if (!await countdown()) return;
    if (!mounted) return;
    startSw = Stopwatch()..start();
    AppPrefs.write('last', selected.join(','));
    userStopped = false;
    muted = false;
    try {
      await cam?.setIsMuted(false);
    } catch (_) {}
    setState(() {
      busy = true;
      message = null;
    });
    try {
      final problem = await preflight();
      if (problem != null) {
        logEvent('Pre-flight stopped the start: $problem');
        setState(() => message = problem);
        return;
      }
      if (selected.contains('youtube')) {
        // Makes sure YouTube has a broadcast waiting, so you do not need to open YouTube Studio first.
        // If this fails (for example the extra permission was not given yet) we go on as before.
        AppPrefs.write('ytTitle', titleCtl.text);
        rememberTitle(titleCtl.text);
        try {
          final pr = await Api.call('POST', '/platforms/youtube/prepare', {'title': titleForYoutube(), 'privacy': privacyOverride ?? ytPrivacy});
          logEvent('YouTube prepare: ${pr['prepared'] == true ? 'broadcast created' : (pr['already'] == true ? 'one already waiting' : 'nothing to do')}');
          debugState['youtubePrepare'] = jsonEncode(pr);
        } catch (e) {
          logEvent('YouTube prepare FAILED: ${shortText(e, 160)}');
          debugState['youtubePrepare'] = 'failed: ${shortText(e, 120)}';
          if (mounted) setState(() => message = 'YouTube setup: ${shortText(e, 140)} Going live anyway.');
        }
      }
      if (localMode) {
        await goLiveLocal();
        return;
      }
      if (selected.contains('youtube')) {
        try {
          await Api.call('POST', '/platforms/youtube/refresh');
        } catch (_) {}
      }
      final r = await Api.call('POST', '/api/stream/start', {'platforms': selected.toList()});
      sessionId = r['sessionId'] as String;
      final ingest = r['ingestUrl'] as String;
      final i = ingest.lastIndexOf('/');
      await applyQuality();
      await startCamera(ingest.substring(i + 1), ingest.substring(0, i));
      debugState['timeToLiveMs'] = '${startSw?.elapsedMilliseconds}';
      setState(() => live = true);
      startPolling();
      startLiveExtras();
    } catch (e) {
      logEvent('Go live failed: ${shortText(e, 200)}');
      setState(() => message = e.toString());
    } finally {
      privacyOverride = null;
      setState(() => busy = false);
    }
  }

  // Stop is split in two so one failure cannot block the other:
  // 1) the camera, 2) the server. If the camera part breaks, the camera is rebuilt from scratch.
  Future<void> stop() async {
    testTimer?.cancel();
    poll?.cancel();
    stopLiveExtras(keepMark: true);
    setState(() => busy = true);
    logEvent('STOP pressed');
    userStopped = true;
    final doneSecs = seconds;
    final doneData = dataUsed;
    final doneMb = dataMb;
    final donePlatforms = selected.toList();
    final doneErrors = errorCounter - errorsAtStart;
    final donePeak = peakViewers;
    final doneHistory = List<int>.from(viewerHistory);
    final doneMarks = List<int>.from(moments);
    var cameraBroke = false;
    try {
      await cam?.stopStreaming();
      logEvent('Camera stopped OK');
    } catch (e) {
      cameraBroke = true;
      logEvent('Camera stop FAILED: ${shortText(e, 200)}');
    }
    if (sessionId != null) {
      try {
        await Api.call('POST', '/api/stream/stop', {'sessionId': sessionId});
        logEvent('Server stop OK');
      } catch (e) {
        logEvent('Server stop FAILED: ${shortText(e, 160)}');
        message = 'Stopped on your phone, but the server did not confirm: ${shortText(e)}';
      }
    }
    AppPrefs.remove('liveSession');
    if (mounted) {
      setState(() {
        live = false;
        busy = false;
      });
    }
    unawaited(recordStream(doneSecs, doneMb, donePlatforms, doneErrors, peak: donePeak));
    unawaited(showSummary(doneSecs, doneData, donePlatforms, doneErrors, peak: donePeak, history: doneHistory, marks: doneMarks));
    if (cameraBroke) {
      // The camera tool is in a bad state: throw it away and start a fresh one.
      logEvent('Rebuilding the camera');
      try {
        await cam?.dispose();
      } catch (_) {}
      if (mounted) setState(() => cam = null);
      await init();
    }
  }

  @override
  void dispose() {
    testTimer?.cancel();
    chatCtl.dispose();
    titleCtl.dispose();
    WidgetsBinding.instance.removeObserver(this);
    poll?.cancel();
    stopLiveExtras();
    try {
      SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    } catch (_) {}
    milestoneTimer?.cancel();
    cam?.dispose();
    super.dispose();
  }

  // ---- v27: milestones, moment marker, health, TikTok-style live view ----
  void checkMilestone(int v) {
    const steps = [1, 5, 10, 25, 50, 100, 250, 500, 1000, 5000, 10000];
    var hit = 0;
    for (final st in steps) {
      if (v >= st) hit = st;
    }
    if (hit > lastMilestone) {
      lastMilestone = hit;
      buzz(strong: true);
      milestoneTimer?.cancel();
      if (mounted) setState(() => milestoneText = hit == 1 ? 'First viewer!' : '$hit viewers!');
      milestoneTimer = Timer(const Duration(seconds: 5), () {
        if (mounted) setState(() => milestoneText = null);
      });
    }
  }

  void markMoment() {
    moments.add(seconds);
    buzz();
    logEvent('Moment marked at ${fmtDuration(seconds)}');
    setState(() {});
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(duration: const Duration(seconds: 1), content: Text('Moment ${moments.length} marked at ${fmtDuration(seconds)}')));
  }

  (String, Color) get healthNow {
    if (ytDown) return ('YouTube not receiving', Colors.red);
    if (weakNetwork) return ('Weak network', Colors.orange);
    if (errorCounter - errorsAtStart > 0) return ('Problems seen', Colors.orange);
    return ('Stream good', Colors.green);
  }

  Widget sideButton(IconData icon, String label, VoidCallback? onTap, {bool active = false, String? badge}) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Stack(clipBehavior: Clip.none, children: [
            roundButton(icon, onTap, active: active),
            if (badge != null)
              Positioned(
                right: -2,
                top: -2,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                  decoration: BoxDecoration(color: brandRed, borderRadius: BorderRadius.circular(10)),
                  child: Text(badge, style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.w800)),
                ),
              ),
          ]),
          Text(label, style: const TextStyle(color: Colors.white, fontSize: 10, shadows: [Shadow(blurRadius: 4, color: Colors.black)])),
        ]),
      );

  void trackChat(Map<String, dynamic> m) {
    final text = '${m['text']}'.trim();
    final author = '${m['author']}';
    final plat = '${m['platform'] ?? ''}';
    final key = '$plat:$author';
    if (text.contains('?') && text.length > 4 && !looksLikeSpam(m)) {
      questions.add({'author': author, 'text': text, 'platform': plat});
      if (questions.length > 50) questions.removeAt(0);
    }
    if (pollOn && !pollVoted.contains(key) && (text == '1' || text == '2')) {
      pollVoted.add(key);
      pollVotes[text] = (pollVotes[text] ?? 0) + 1;
    }
    if (gaOn && gaWinner == null && text.toLowerCase() == gaWord.toLowerCase()) {
      gaEntries[key] = plat.isEmpty ? author : '$author ($plat)';
    }
  }

  void pickWinner() {
    if (gaEntries.isEmpty) return;
    final names = gaEntries.values.toList();
    final i = DateTime.now().microsecondsSinceEpoch % names.length;
    setState(() => gaWinner = names[i]);
    buzz(strong: true);
  }

  Future<void> startPoll() async {
    final q = TextEditingController();
    final a = TextEditingController();
    final b = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Poll for all chats'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(controller: q, decoration: const InputDecoration(labelText: 'Question')),
          TextField(controller: a, decoration: const InputDecoration(labelText: 'Choice 1 (viewers type 1)')),
          TextField(controller: b, decoration: const InputDecoration(labelText: 'Choice 2 (viewers type 2)')),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Start')),
        ],
      ),
    );
    if (ok != true || q.text.trim().isEmpty || !mounted) return;
    setState(() {
      pollQ = q.text.trim();
      pollA = a.text.trim().isEmpty ? 'Yes' : a.text.trim();
      pollB = b.text.trim().isEmpty ? 'No' : b.text.trim();
      pollVotes = {'1': 0, '2': 0};
      pollVoted.clear();
      pollOn = true;
      showMore = false;
    });
    unawaited(sendLiveChat('POLL: $pollQ  Type 1 for $pollA or 2 for $pollB'));
  }

  Future<void> startGiveaway() async {
    final w = TextEditingController(text: gaWord);
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Giveaway'),
        content: TextField(controller: w, decoration: const InputDecoration(labelText: 'Word viewers type to enter')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Start')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      gaWord = w.text.trim().isEmpty ? '!enter' : w.text.trim();
      gaEntries.clear();
      gaWinner = null;
      gaOn = true;
      showMore = false;
    });
    unawaited(sendLiveChat('GIVEAWAY: type $gaWord to enter'));
  }

  void showQuestions() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (c) => StatefulBuilder(
        builder: (c2, setS) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Questions (${questions.length})', style: Theme.of(c2).textTheme.titleMedium),
              const SizedBox(height: 4),
              const Text('Tap a question to put it on screen. Tap the tick when answered.'),
              const SizedBox(height: 8),
              if (questions.isEmpty) const Text('No questions yet. Chat messages with a ? appear here.'),
              Flexible(
                child: ListView(shrinkWrap: true, children: [
                  for (final q in questions.reversed.toList())
                    ListTile(
                      dense: true,
                      leading: PlatformLogo(name: q['platform'] ?? '', size: 24),
                      title: Text(q['text'] ?? ''),
                      subtitle: Text(q['author'] ?? ''),
                      onTap: () {
                        setState(() {
                          pinnedText = q['text'];
                          pinnedAuthor = q['author'];
                          questions.remove(q);
                        });
                        Navigator.pop(c);
                        buzz();
                      },
                      trailing: IconButton(
                        icon: const Icon(Icons.done),
                        onPressed: () {
                          questions.remove(q);
                          setS(() {});
                          setState(() {});
                        },
                      ),
                    ),
                ]),
              ),
            ]),
          ),
        ),
      ),
    );
  }

  Widget toolsCard() => SurfaceCard(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Column(children: [
          ListTile(
            leading: const Icon(Icons.help_outline),
            title: Text('Questions (${questions.length})'),
            subtitle: const Text('Questions from all chats in one list'),
            onTap: showQuestions,
          ),
          ListTile(
            leading: const Icon(Icons.poll_outlined),
            title: Text(pollOn ? 'End poll' : 'Start a poll'),
            subtitle: Text(pollOn ? '1: ${pollVotes['1']}   2: ${pollVotes['2']}   (viewers type 1 or 2)' : 'One question, votes counted from every chat'),
            onTap: pollOn ? () => setState(() => pollOn = false) : startPoll,
          ),
          ListTile(
            leading: const Icon(Icons.card_giftcard),
            title: Text(!gaOn ? 'Start a giveaway' : (gaWinner != null ? 'Winner: $gaWinner' : 'Pick a winner')),
            subtitle: Text(!gaOn ? 'Viewers type a word, you pick one at random' : (gaWinner != null ? 'Tap to close' : '${gaEntries.length} entered (type $gaWord)')),
            onTap: !gaOn ? startGiveaway : (gaWinner != null ? () => setState(() => gaOn = false) : pickWinner),
          ),
        ]),
      );

  Widget toolCard(List<Widget> kids) => Container(
        margin: const EdgeInsets.only(bottom: 6),
        padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
        decoration: BoxDecoration(color: const Color(0xDD1B1E2B), borderRadius: BorderRadius.circular(14)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: kids),
      );

  List<Widget> toolCards() {
    final out = <Widget>[];
    if (pollOn) {
      final a = pollVotes['1'] ?? 0;
      final b = pollVotes['2'] ?? 0;
      final tot = a + b;
      Widget bar(String label, int v) => Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Row(children: [
              Expanded(
                child: Stack(children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: LinearProgressIndicator(value: tot == 0 ? 0.0 : v / tot, minHeight: 20, backgroundColor: Colors.white12, color: brandRed),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(left: 8, top: 2),
                    child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w700)),
                  ),
                ]),
              ),
              const SizedBox(width: 8),
              Text('$v', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800)),
            ]),
          );
      out.add(toolCard([
        Row(children: [
          Expanded(child: Text(pollQ, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 13))),
          IconButton(
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(),
            onPressed: () => setState(() => pollOn = false),
            icon: const Icon(Icons.close, size: 18, color: Colors.white),
          ),
        ]),
        bar('1  $pollA', a),
        bar('2  $pollB', b),
      ]));
    }
    if (gaOn) {
      out.add(toolCard([
        Row(children: [
          const Icon(Icons.card_giftcard, size: 16, color: Colors.white),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              gaWinner != null ? 'Winner: $gaWinner' : 'Giveaway: type $gaWord  (${gaEntries.length} entered)',
              style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 13),
            ),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(),
            onPressed: () => setState(() => gaOn = false),
            icon: const Icon(Icons.close, size: 18, color: Colors.white),
          ),
        ]),
        if (gaWinner == null && gaEntries.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: FilledButton(onPressed: pickWinner, child: const Text('Pick winner')),
          ),
      ]));
    }
    return out;
  }

  bool looksLikeSpam(Map<String, dynamic> m) {
    final t = '${m['text']}'.toLowerCase();
    if (RegExp(r'https?:|www\.|\.com\b|\.ly\b|t\.me/|wa\.me/').hasMatch(t)) return true;
    for (final w in const ['buy followers', 'free followers', 'cheap viewers', 'buy viewers', 'followers for', 'viewers for']) {
      if (t.contains(w)) return true;
    }
    return false;
  }

  Widget chatOverlay() {
    final clean = spamShield ? liveChat.where((m) => !looksLikeSpam(m)).toList() : liveChat;
    final msgs = clean.length > 6 ? clean.sublist(clean.length - 6) : clean;
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
      ...toolCards(),
      if (pinnedText != null)
        Container(
          margin: const EdgeInsets.only(bottom: 6),
          padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
          decoration: BoxDecoration(color: const Color(0xCC7C4DFF), borderRadius: BorderRadius.circular(14)),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.push_pin, size: 14, color: Colors.white),
            const SizedBox(width: 6),
            Flexible(child: Text('${pinnedAuthor ?? ''}: $pinnedText', maxLines: 3, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600))),
            IconButton(
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(),
              onPressed: () => setState(() => pinnedText = null),
              icon: const Icon(Icons.close, size: 16, color: Colors.white),
            ),
          ]),
        ),
      for (final m in msgs)
        GestureDetector(
          onLongPress: () {
            setState(() {
              pinnedText = '${m['text']}';
              pinnedAuthor = '${m['author']}';
            });
            buzz();
          },
          child: Container(
            margin: const EdgeInsets.only(bottom: 4),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(14)),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              PlatformLogo(name: '${m['platform'] ?? ''}', size: 16),
              const SizedBox(width: 6),
              Flexible(
                child: Text.rich(
                  TextSpan(children: [
                    TextSpan(text: '${m['author']}  ', style: const TextStyle(fontWeight: FontWeight.w800, color: Color(0xFFFFD54F))),
                    TextSpan(text: '${m['text']}', style: const TextStyle(color: Colors.white)),
                  ]),
                  style: const TextStyle(fontSize: 13),
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ]),
          ),
        ),
    ]);
  }

  Widget chatInput() => Row(children: [
        Expanded(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(24)),
            child: TextField(
              controller: chatCtl,
              maxLength: 200,
              style: const TextStyle(color: Colors.white),
              decoration: const InputDecoration(hintText: 'Say something...', hintStyle: TextStyle(color: Colors.white60), counterText: '', border: InputBorder.none, filled: false, isDense: true),
              onSubmitted: (v) => sendLiveChat(v),
            ),
          ),
        ),
        IconButton(onPressed: chatSending ? null : () => sendLiveChat(chatCtl.text), icon: const Icon(Icons.send, color: Colors.white)),
      ]);

  Widget sheetFrame(String title, Widget body, VoidCallback close) => FractionallySizedBox(
        heightFactor: 0.78,
        child: Container(
          width: double.infinity,
          decoration: BoxDecoration(color: Theme.of(context).scaffoldBackgroundColor, borderRadius: const BorderRadius.vertical(top: Radius.circular(24))),
          child: Column(children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 8, 0),
              child: Row(children: [
                Text(title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
                const Spacer(),
                IconButton(onPressed: close, icon: const Icon(Icons.close)),
              ]),
            ),
            Expanded(child: SingleChildScrollView(padding: const EdgeInsets.only(bottom: 16), child: body)),
          ]),
        ),
      );

  Widget viewersBody() {
    final plats = livePlatforms.whereType<Map>().toList();
    var sum = 0;
    for (final p in plats) {
      sum += viewersOf(p);
    }
    const grey = Color(0xFFAAAABB);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(children: [
        GlowCard(
          glow: brandRed,
          padding: const EdgeInsets.all(18),
          child: Column(children: [
            Text(fmtNum(liveStats['totalViewers'] ?? 0), style: const TextStyle(fontSize: 52, fontWeight: FontWeight.w900, color: Colors.white)),
            const Text('watching now', style: TextStyle(color: grey)),
            const SizedBox(height: 4),
            Text('Peak $peakViewers   |   ${fmtNum(liveStats['totalLikes'] ?? 0)} likes   |   ${fmtNum(liveStats['totalComments'] ?? 0)} comments', style: const TextStyle(color: grey, fontSize: 12)),
            const SizedBox(height: 12),
            shareBar(plats),
          ]),
        ),
        const SizedBox(height: 10),
        if (plats.isEmpty)
          const Padding(
            padding: EdgeInsets.all(16),
            child: Text('No viewer numbers yet. They appear for YouTube, Twitch and Kick when connected automatically, and for Rumble once you paste its API URL.', textAlign: TextAlign.center),
          ),
        for (final p in plats)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: GlowCard(
              glow: platformColor('${p['name']}'),
              child: Row(children: [
                PlatformLogo(name: '${p['name']}', size: 40),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(capFirst('${p['name']}'), style: const TextStyle(fontWeight: FontWeight.w800, color: Colors.white, fontSize: 16)),
                    Text(p['live'] == true ? 'LIVE  |  ${sum > 0 ? (viewersOf(p) * 100 / sum).round() : 0}% of viewers' : 'not live there yet', style: TextStyle(fontSize: 12, color: p['live'] == true ? Colors.greenAccent : grey)),
                    Text('${fmtNum(p['likes'] ?? 0)} likes   ${fmtNum(p['comments'] ?? 0)} comments', style: const TextStyle(fontSize: 11, color: grey)),
                  ]),
                ),
                Text(fmtNum(p['viewers'] ?? 0), style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w900, color: Colors.white)),
              ]),
            ),
          ),
        if (viewerHistory.length >= 2)
          GlowCard(
            glow: const Color(0xFF7C4DFF),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Viewers over time', style: TextStyle(fontWeight: FontWeight.w800, color: Colors.white)),
              const SizedBox(height: 8),
              SizedBox(height: 70, width: double.infinity, child: CustomPaint(painter: SparkPainter(List<int>.from(viewerHistory), brandRed))),
            ]),
          ),
      ]),
    );
  }

  void troubleshoot() {
    final tips = <String>[];
    if (ytDown) tips.add('YouTube says it is not receiving video. Wait 20 seconds. If it stays red, stop and go live again.');
    if (weakNetwork) tips.add('Your network is weak. Move closer to the router, or switch between Wi-Fi and mobile data. Choosing Data saver quality on the Profile tab also helps.');
    if (muted) tips.add('Your mic is off. Tap the Mic button on the right to turn it on.');
    if (errorCounter - errorsAtStart > 0) tips.add('Some problems were seen. Look at the platform list on the left: a platform that says not yet may still be starting.');
    if (tips.isEmpty) tips.add('Everything looks good from here.');
    if (localMode) tips.add('Local mode: keep Termux open with the relay running, or the platforms will not get your video.');
    showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Stream check'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          for (final x in tips) Padding(padding: const EdgeInsets.only(bottom: 8), child: Text(x)),
        ]),
        actions: [TextButton(onPressed: () => Navigator.pop(c), child: const Text('OK'))],
      ),
    );
  }

  List<Widget> liveOverlays() {
    final hp = healthNow;
    final total = fmtNum(liveStats['totalViewers'] ?? 0);
    return [
      if (!cleanView)
        Positioned(
          top: 12,
          left: 12,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            pill('LIVE  ${fmtDuration(seconds)}', brandRed, icon: Icons.circle),
            const SizedBox(height: 6),
            GestureDetector(
              onTap: () => setState(() {
                showViewers = true;
                showMore = false;
              }),
              child: pill('$total watching', Colors.black54, icon: Icons.visibility_outlined),
            ),
            const SizedBox(height: 6),
            pill('${fmtNum(likesAndFollows)} likes & follows', Colors.black54, icon: Icons.favorite_border),
            const SizedBox(height: 6),
            pill('${fmtNum(commentsSeen)} comments', Colors.black54, icon: Icons.chat_bubble_outline),
            const SizedBox(height: 6),
            GestureDetector(onTap: troubleshoot, child: pill(hp.$1, hp.$2.withAlpha(220), icon: Icons.favorite)),
            platformChips(),
            if (muted) ...[
              const SizedBox(height: 6),
              pill('MIC OFF', Colors.orange, icon: Icons.mic_off),
            ],
          ]),
        ),
      if (milestoneText != null)
        Positioned(
          top: 80,
          left: 0,
          right: 0,
          child: Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
              decoration: BoxDecoration(
                gradient: const LinearGradient(colors: [Color(0xFFFF4B4B), Color(0xFF7C4DFF)]),
                borderRadius: BorderRadius.circular(30),
                boxShadow: const [BoxShadow(color: Color(0x88FF4B4B), blurRadius: 24)],
              ),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.celebration, color: Colors.white),
                const SizedBox(width: 8),
                Text('$milestoneText', style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w900)),
              ]),
            ),
          ),
        ),
      if (!cleanView)
        Positioned(
          left: 10,
          right: 84,
          bottom: 6,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            chatOverlay(),
            chatInput(),
          ]),
        ),
      Positioned(
        right: 8,
        top: 100,
        bottom: 10,
        child: SingleChildScrollView(reverse: true, child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (!cleanView) ...[
            sideButton(muted ? Icons.mic_off : Icons.mic, muted ? 'Mic off' : 'Mic', cam == null ? null : toggleMic, active: muted),
            sideButton(Icons.cameraswitch, 'Flip', (cam == null || busy) ? null : flipCamera),
            sideButton(Icons.bookmark_add, 'Mark', markMoment, badge: moments.isEmpty ? null : '${moments.length}'),
            sideButton(Icons.battery_saver, 'Saver', () => setState(() => saverOn = true)),
            sideButton(Icons.tune, 'More', () => setState(() {
                  showMore = true;
                  showViewers = false;
                })),
          ],
          sideButton(cleanView ? Icons.visibility : Icons.visibility_off, cleanView ? 'Show' : 'Clean', () => setState(() => cleanView = !cleanView)),
        ])),
      ),
      if (showViewers || showMore)
        Positioned.fill(
          child: GestureDetector(
            onTap: () => setState(() {
              showViewers = false;
              showMore = false;
            }),
            child: Container(color: Colors.black45),
          ),
        ),
      if (showViewers) Align(alignment: Alignment.bottomCenter, child: sheetFrame('Viewers', viewersBody(), () => setState(() => showViewers = false))),
      if (showMore) Align(alignment: Alignment.bottomCenter, child: sheetFrame('More', livePanel(), () => setState(() => showMore = false))),
      if (saverOn)
        Positioned.fill(
          child: GestureDetector(
            onTap: () => setState(() => saverOn = false),
            child: Container(
              color: Colors.black,
              alignment: Alignment.center,
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.sensors, color: brandRed, size: 36),
                const SizedBox(height: 10),
                Text('LIVE  ${fmtDuration(seconds)}', style: const TextStyle(color: Colors.white54, fontSize: 18, fontWeight: FontWeight.w700)),
                Text('$total watching', style: const TextStyle(color: Colors.white38)),
                const SizedBox(height: 16),
                const Text('Still streaming. Tap anywhere to wake.', style: TextStyle(color: Colors.white38, fontSize: 12)),
              ]),
            ),
          ),
        ),
    ];
  }

  // One stage for the tall screen, before and during the live. The camera picture is always the
  // first child in the same place, so going live only changes its size. It is never rebuilt.
  Widget tallStage() => Column(children: [
        Expanded(
          child: LayoutBuilder(builder: (ctx, box) {
            final h = box.maxHeight;
            return Stack(children: [
              Positioned(
                left: live ? 0 : 16,
                right: live ? 0 : 16,
                top: live ? 0 : 4,
                height: live ? h : 250,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(live ? 0 : 22),
                  child: Container(color: Colors.black, child: preview()),
                ),
              ),
              if (!live) ...[
                Positioned(
                  left: 0,
                  right: 0,
                  top: 264,
                  bottom: 0,
                  child: SingleChildScrollView(child: Column(children: panel())),
                ),
                Positioned(right: 26, top: 206, child: roundButton(Icons.cameraswitch, (cam == null || busy) ? null : flipCamera)),
              ],
              if (live) ...liveOverlays(),
            ]);
          }),
        ),
        bottomBar(),
      ]);

  (String, Color) chipWord(String n) {
    for (final p in livePlatforms) {
      if (p is Map && p['name'] == n) {
        if (p['live'] == true) return ('LIVE', Colors.greenAccent);
        return ('not yet', Colors.orangeAccent);
      }
    }
    return ('sending', Colors.lightBlueAccent);
  }

  Widget platformChip(String n) {
    final w = chipWord(n);
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Container(
        padding: const EdgeInsets.fromLTRB(4, 4, 10, 4),
        decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(20)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          PlatformLogo(name: n, size: 20),
          const SizedBox(width: 6),
          Text('${capFirst(n)}  ', style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w700)),
          Text(w.$1, style: TextStyle(color: w.$2, fontSize: 12, fontWeight: FontWeight.w800)),
        ]),
      ),
    );
  }

  Widget platformChips() => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        for (final n in selected) platformChip(n),
      ]);

  Widget preview() => KeyedSubtree(
        key: previewKey,
        child: cam == null
            ? const Center(child: CircularProgressIndicator())
            : Stack(children: [
                Positioned.fill(child: ApiVideoCameraPreview(controller: cam!)),
                Positioned(
                  top: 8,
                  right: 8,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(color: const Color(0xFF12141C), borderRadius: BorderRadius.circular(8)),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      const ScreamerMark(size: 30),
                      const SizedBox(width: 8),
                      const Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                        Text('Streaming from', style: TextStyle(fontSize: 9, color: Color(0xFFAAAABB))),
                        Text('Screamer', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: Colors.white)),
                        Text('coming soon', style: TextStyle(fontSize: 9, fontWeight: FontWeight.w700, color: Color(0xFFFF6B6B))),
                      ]),
                    ]),
                  ),
                ),
              ]),
      );

  Widget shapePicker() => Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
        child: Column(children: [
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'wide', label: Text('Wide'), icon: Icon(Icons.stay_current_landscape)),
              ButtonSegment(value: 'tall', label: Text('Tall'), icon: Icon(Icons.stay_current_portrait)),
            ],
            selected: {shape},
            onSelectionChanged: live ? null : (v) => setShape(v.first),
          ),
          if (shapeAdvice != null)
            Padding(padding: const EdgeInsets.only(top: 4), child: Text(shapeAdvice!, style: Theme.of(context).textTheme.bodySmall, textAlign: TextAlign.center)),
        ]),
      );

  // What we know about one platform right now, in plain words, with a colour.
  // Only YouTube and Twitch can be checked by the server. For the others we only know we are sending.
  (String, Color) platformState(String n) {
    final fromServer = statuses[n];
    if (fromServer != null && !localMode) {
      if (fromServer == 'live' || fromServer == 'running') return ('sending', Colors.green);
      if (fromServer == 'retrying') return ('retrying', Colors.orange);
      if (fromServer == 'failed' || fromServer == 'error') return ('error', Colors.red);
      return (fromServer, Colors.orange);
    }
    for (final p in livePlatforms) {
      if (p is Map && p['name'] == n) {
        if (p['checked'] == false) return ('could not check (${shortText(p['reason'], 60)})', Colors.orange);
        // Is YouTube really receiving our video right now? (stream status from YouTube, checked every 15 s)
        final ing = p['ingest'];
        var rx = '';
        var rxOk = true;
        if (ing is Map) {
          rxOk = ing['stream'] == 'active';
          rx = rxOk ? ', receiving video${ing['health'] != null ? ' (${ing['health']})' : ''}' : ', NOT receiving video';
        }
        debugState['youtubeIngest'] = '${p['ingest']}';
        if (p['live'] == true) return ('LIVE, ${fmtNum(p['viewers'])} watching$rx', rxOk ? Colors.green : Colors.red);
        return ('sending. ${n.isEmpty ? n : n[0].toUpperCase() + n.substring(1)} says: ${shortText(p['reason'] ?? 'not live yet', 60)}$rx', Colors.orange);
      }
    }
    return localMode ? ('sending (not checked)', Colors.blueGrey) : ('starting', Colors.orange);
  }

  Widget platformStatusRow() => Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
        child: Wrap(spacing: 8, runSpacing: 6, children: [
          for (final n in selected)
            Builder(builder: (context) {
              final st = platformState(n);
              return Chip(
                avatar: Icon(Icons.circle, size: 12, color: st.$2),
                label: Text('$n: ${st.$1}', style: const TextStyle(fontSize: 12)),
                visualDensity: VisualDensity.compact,
              );
            }),
        ]),
      );

  bool optionsOpen = false;
  bool checking = false;
  List<(String, bool, String)>? readyResults;
  bool muted = false;
  bool testRunning = false;
  String qualityChoice = 'balanced';
  List<String> recentTitles = [];
  bool countdownOn = true; // 3-2-1 before going live
  // ---- v27: TikTok-style live screen ----
  bool cleanView = false;
  bool newLive = true; // the TikTok-style tall screen. The switch in settings turns it off.
  final GlobalKey previewKey = GlobalKey(); // keeps the camera picture alive when the layout changes
  bool saverOn = false;
  bool showMore = false;
  // ---- v32: question queue, poll, giveaway ----
  final List<Map<String, String>> questions = [];
  bool pollOn = false;
  String pollQ = '';
  String pollA = 'Yes';
  String pollB = 'No';
  Map<String, int> pollVotes = {'1': 0, '2': 0};
  final Set<String> pollVoted = {};
  bool gaOn = false;
  String gaWord = '!enter';
  final Map<String, String> gaEntries = {};
  String? gaWinner;
  bool spamShield = true; // hides links and spam phrases in the live chat on your screen
  bool showViewers = false;
  final List<int> moments = [];
  String? pinnedText;
  String? pinnedAuthor;
  String? milestoneText;
  Timer? milestoneTimer;
  int lastMilestone = 0;
  bool confirmStopOn = true; // ask before STOP
  bool vibrateOn = true; // buzz on start and on problems
  int autoStopMin = 0; // 0 = off
  Timer? autoStopTimer;
  String notes = '';
  int dataCapGb = 0; // 0 = off; warns when the data estimate passes this
  bool capWarned = false;
  int peakViewers = 0;
  bool datedTitle = false; // add today's date to the YouTube title
  int mutedSeconds = 0;
  final List<int> statMs = [];
  Stopwatch? startSw;
  // v23
  final List<Map<String, dynamic>> liveChat = [];
  int commentsSeen = 0;
  final Map<String, int> followBase = {};
  int chatNext = 0;
  bool chatPrimed = false;
  Timer? chatTimer;
  final chatCtl = TextEditingController();
  bool chatSending = false;
  List<String> quickReplies = ['Thanks for watching!', 'Welcome, glad you are here!', 'Follow so you do not miss the next one!'];
  final List<int> viewerHistory = [];
  int episode = 1;
  bool checklistOn = false;
  List<String> checklist = ['Phone is charging or above 50%', 'Do Not Disturb is on', 'Light and background are ready', 'Sound tested', 'Title is ready'];
  bool speedTesting = false;
  double? speedMbps;
  int? speedPing;
  String? speedText;
  String? speedQuality;
  String? speedError;

  Future<void> loadChoices() async {
    final q = await AppPrefs.read('quality');
    final raw = await AppPrefs.read('ytTitles');
    final cd = await AppPrefs.read('countdown');
      final nl = await AppPrefs.read('newLive');
      final ss = await AppPrefs.read('spamShield');
    final cs = await AppPrefs.read('confirmStop');
    final vb = await AppPrefs.read('vibrate');
    final asm = int.tryParse((await AppPrefs.read('autoStop')) ?? '') ?? 0;
    final nt = await AppPrefs.read('notes');
    final dc = int.tryParse((await AppPrefs.read('dataCap')) ?? '') ?? 0;
    final dt = await AppPrefs.read('datedTitle');
    final ep = int.tryParse((await AppPrefs.read('episode')) ?? '') ?? 1;
    final clOn = await AppPrefs.read('checklistOn');
    var clItems = <String>[];
    var qrItems = <String>[];
    try {
      final rawCl = await AppPrefs.read('checklist');
      if (rawCl != null && rawCl.isNotEmpty) clItems = (jsonDecode(rawCl) as List).map((e) => '$e').toList();
      final rawQr = await AppPrefs.read('quickReplies');
      if (rawQr != null && rawQr.isNotEmpty) qrItems = (jsonDecode(rawQr) as List).map((e) => '$e').toList();
    } catch (_) {}
    var titles = <String>[];
    try {
      if (raw != null && raw.isNotEmpty) titles = (jsonDecode(raw) as List).map((e) => '$e').toList();
    } catch (_) {}
    if (mounted) {
      setState(() {
        qualityChoice = (q == 'low' || q == 'high') ? q! : 'balanced';
        recentTitles = titles;
        countdownOn = cd != '0';
        newLive = nl != '0';
        spamShield = ss != '0';
        confirmStopOn = cs != '0';
        vibrateOn = vb != '0';
        autoStopMin = (asm == 30 || asm == 60 || asm == 120) ? asm : 0;
        notes = nt ?? '';
        dataCapGb = (dc == 1 || dc == 2 || dc == 5) ? dc : 0;
        datedTitle = dt == '1';
        episode = ep < 1 ? 1 : ep;
        checklistOn = clOn == '1';
        if (clItems.isNotEmpty) checklist = clItems;
        if (qrItems.isNotEmpty) quickReplies = qrItems;
      });
    }
  }

  Future<void> rememberTitle(String t) async {
    final title = t.trim();
    if (title.isEmpty) return;
    final list = [title, ...recentTitles.where((x) => x != title)].take(5).toList();
    recentTitles = list;
    await AppPrefs.write('ytTitles', jsonEncode(list));
  }

  // ---- v21: countdown, confirm stop, auto-stop, notes, vibration ----
  void buzz({bool strong = false}) {
    if (!vibrateOn) return;
    try {
      if (strong) {
        HapticFeedback.heavyImpact();
      } else {
        HapticFeedback.mediumImpact();
      }
    } catch (_) {}
  }

  int get autoStopLeft {
    final left = autoStopMin * 60 - seconds;
    return left < 0 ? 0 : left;
  }

  // 3-2-1 before going live. Returns false if you tap Cancel.
  Future<bool> countdown() async {
    if (!countdownOn || testRunning) return true;
    final n = ValueNotifier<int>(3);
    BuildContext? dctx;
    var cancelled = false;
    final t = Timer.periodic(const Duration(seconds: 1), (tm) {
      n.value = n.value - 1;
      if (n.value <= 0) {
        tm.cancel();
        final d = dctx;
        if (!cancelled && d != null && d.mounted) Navigator.pop(d);
      }
    });
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (c) {
        dctx = c;
        return AlertDialog(
          title: const Text('Going live in...'),
          content: ValueListenableBuilder<int>(
            valueListenable: n,
            builder: (c2, v, _) => Center(heightFactor: 1.3, child: Text('${v < 1 ? 1 : v}', style: const TextStyle(fontSize: 64, fontWeight: FontWeight.w800, color: brandRed))),
          ),
          actions: [
            TextButton(
              onPressed: () {
                cancelled = true;
                t.cancel();
                Navigator.pop(c);
              },
              child: const Text('Cancel'),
            ),
          ],
        );
      },
    );
    t.cancel();
    logEvent('Countdown ${cancelled ? 'cancelled' : 'finished'}');
    return !cancelled;
  }

  // STOP asks first (can be switched off in Options), so a slip of the thumb does not end the show.
  Future<void> askStop() async {
    if (!confirmStopOn || testRunning) {
      stop();
      return;
    }
    final sure = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Stop the stream?'),
        content: Text('You have been live for ${fmtDuration(seconds)}. This stops it on every platform.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Keep live')),
          FilledButton(style: FilledButton.styleFrom(backgroundColor: brandRed, foregroundColor: Colors.white), onPressed: () => Navigator.pop(c, true), child: const Text('Stop')),
        ],
      ),
    );
    if (sure == true && live && !busy && mounted) stop();
  }

  Future<void> editNotes() async {
    final ctl = TextEditingController(text: notes);
    final saved = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('My notes'),
        content: TextField(
          controller: ctl,
          minLines: 4,
          maxLines: 8,
          maxLength: 1000,
          decoration: const InputDecoration(hintText: 'Talking points, links, what to say. Only you see this.'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(c, ctl.text), child: const Text('Save')),
        ],
      ),
    );
    if (saved == null) return;
    notes = saved;
    await AppPrefs.write('notes', saved);
    if (mounted) setState(() {});
  }

  // ---- v23: live chat on the Go Live screen ----
  Future<void> fetchChat() async {
    if (!live) return;
    try {
      final r = await Api.call('GET', '/chat?since=$chatNext');
      final list = (r['messages'] as List?) ?? [];
      final nx = (r['next'] as num?)?.toInt() ?? chatNext;
      if (!mounted) return;
      setState(() {
        // The first answer is old chat from before this stream: skip it and only remember the position.
        if (chatPrimed) {
          for (final m in list) {
            liveChat.add(Map<String, dynamic>.from(m as Map));
            commentsSeen++;
            trackChat(liveChat.last);
          }
          if (liveChat.length > 30) liveChat.removeRange(0, liveChat.length - 30);
        }
        chatPrimed = true;
        chatNext = nx;
      });
    } catch (_) {}
  }

  Future<void> sendLiveChat(String text) async {
    final t = text.trim();
    if (t.isEmpty || chatSending) return;
    setState(() => chatSending = true);
    try {
      await Api.call('POST', '/api/chat/reply', {'text': t});
      chatCtl.clear();
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Sent to YouTube chat.')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(shortText(friendly(e), 160))));
    } finally {
      if (mounted) setState(() => chatSending = false);
    }
  }

  Widget chatCard() {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final last = liveChat.length > 5 ? liveChat.sublist(liveChat.length - 5) : liveChat;
    return SurfaceCard(
      padding: const EdgeInsets.fromLTRB(14, 12, 8, 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Icon(Icons.chat_bubble_outline, size: 18, color: muted),
          const SizedBox(width: 8),
          const Text('Live chat', style: TextStyle(fontWeight: FontWeight.w700)),
          const Spacer(),
          Padding(padding: const EdgeInsets.only(right: 6), child: Text('YouTube, Twitch, Rumble', style: TextStyle(fontSize: 11, color: muted))),
        ]),
        const SizedBox(height: 6),
        if (last.isEmpty) Text('No messages yet.', style: TextStyle(color: muted, fontSize: 13)),
        for (final m in last)
          Padding(
            padding: const EdgeInsets.only(bottom: 4, right: 6),
            child: Text.rich(
              TextSpan(children: [
                TextSpan(text: '${m['author']}  ', style: const TextStyle(fontWeight: FontWeight.w700)),
                TextSpan(text: '${m['text']}'),
              ]),
              style: const TextStyle(fontSize: 13),
            ),
          ),
        if (quickReplies.isNotEmpty)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(children: [
              for (final q in quickReplies.take(4))
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ActionChip(label: Text(shortText(q, 24)), onPressed: chatSending ? null : () => sendLiveChat(q)),
                ),
            ]),
          ),
        Row(children: [
          Expanded(
            child: TextField(
              controller: chatCtl,
              maxLength: 200,
              decoration: const InputDecoration(hintText: 'Reply in YouTube chat', counterText: '', isDense: true),
              onSubmitted: (v) => sendLiveChat(v),
            ),
          ),
          IconButton(onPressed: chatSending ? null : () => sendLiveChat(chatCtl.text), icon: const Icon(Icons.send)),
        ]),
      ]),
    );
  }

  // ---- v23: viewers over time ----
  Widget viewersCard() {
    if (viewerHistory.length < 2) return const SizedBox.shrink();
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return SurfaceCard(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Text('Viewers over time', style: TextStyle(fontWeight: FontWeight.w700)),
          const Spacer(),
          Text('now ${viewerHistory.last}   peak $peakViewers', style: TextStyle(fontSize: 12, color: muted)),
        ]),
        const SizedBox(height: 8),
        SizedBox(height: 60, width: double.infinity, child: CustomPaint(painter: SparkPainter(List<int>.from(viewerHistory), brandRed))),
        const SizedBox(height: 4),
        Text('YouTube, Twitch and Rumble only. One point every 15 seconds.', style: TextStyle(fontSize: 11, color: muted)),
      ]),
    );
  }

  // ---- v23: stream that did not end properly (app closed or killed while live) ----
  Future<void> checkLeftover() async {
    await Future.delayed(const Duration(seconds: 3));
    if (!mounted || live) return;
    final raw = await AppPrefs.read('liveSession');
    if (raw == null || raw.isEmpty) return;
    String? sid;
    var when = '';
    var plats = '';
    try {
      final m = jsonDecode(raw) as Map;
      sid = m['sid']?.toString();
      final at = DateTime.tryParse('${m['at']}');
      when = at == null ? '' : fmtWhen(at.toLocal());
      plats = '${m['platforms'] ?? ''}';
    } catch (_) {}
    if (!mounted || live) return;
    final hasSession = sid != null && sid.isNotEmpty;
    logEvent('Found a stream that did not end properly: session=${hasSession ? 'yes' : 'none (Local mode)'}');
    final stopIt = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Your last stream did not end properly'),
        content: Text(
          'Screamer was closed while you were live${when.isEmpty ? '' : ' (started $when)'}${plats.isEmpty ? '' : ' on $plats'}.\n\n'
          '${hasSession ? 'It may still be running on the server. Stopping it makes sure nothing keeps running.' : 'It was in Local mode. If Termux is still running, open Termux and press CTRL and C, or close Termux.'}',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(hasSession ? 'Leave it' : 'OK')),
          if (hasSession) FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Stop it now')),
        ],
      ),
    );
    await AppPrefs.remove('liveSession');
    if (stopIt == true && hasSession) {
      try {
        await Api.call('POST', '/api/stream/stop', {'sessionId': sid});
        logEvent('Leftover stream stopped');
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Stopped.')));
      } catch (e) {
        logEvent('Leftover stop failed: ${shortText(e, 120)}');
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(shortText(friendly(e), 140))));
      }
    }
  }

  // ---- v23: my checklist before going live ----
  Future<bool> runChecklist() async {
    if (!checklistOn || checklist.isEmpty || testRunning) return true;
    final ticked = List<bool>.filled(checklist.length, false);
    final res = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (c) => StatefulBuilder(builder: (c2, setS) {
        final all = ticked.every((t) => t);
        return AlertDialog(
          title: const Text('Before you go live'),
          content: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              for (var i = 0; i < checklist.length; i++)
                CheckboxListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: ticked[i],
                  title: Text(checklist[i]),
                  onChanged: (v) => setS(() => ticked[i] = v ?? false),
                ),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, 'cancel'), child: const Text('Cancel')),
            TextButton(onPressed: () => Navigator.pop(c, 'skip'), child: const Text('Skip')),
            FilledButton(onPressed: all ? () => Navigator.pop(c, 'go') : null, child: const Text('Go live')),
          ],
        );
      }),
    );
    logEvent('Checklist: ${res ?? 'closed'}');
    return res == 'go' || res == 'skip';
  }

  Future<void> editChecklist() async {
    final ctl = TextEditingController(text: checklist.join('\n'));
    final saved = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('My checklist'),
        content: TextField(controller: ctl, minLines: 5, maxLines: 10, decoration: const InputDecoration(hintText: 'One item per line (up to 8)')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(c, ctl.text), child: const Text('Save')),
        ],
      ),
    );
    if (saved == null) return;
    final items = saved.split('\n').map((e) => e.trim()).where((e) => e.isNotEmpty).map((e) => shortText(e, 60)).take(8).toList();
    if (items.isEmpty) return;
    if (mounted) setState(() => checklist = items);
    await AppPrefs.write('checklist', jsonEncode(items));
  }

  // ---- v23: episode number for titles that contain {n} ----
  Future<void> editEpisode() async {
    final ctl = TextEditingController(text: '$episode');
    final saved = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Next episode number'),
        content: TextField(
          controller: ctl,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(helperText: 'Write {n} in your YouTube title. It becomes this number and goes up by 1 after each stream.'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(c, ctl.text.trim()), child: const Text('Save')),
        ],
      ),
    );
    final v = int.tryParse(saved ?? '');
    if (v == null || v < 1) return;
    if (mounted) setState(() => episode = v);
    await AppPrefs.write('episode', '$v');
  }

  // ---- v23: test my connection, then suggest a video quality ----
  Future<void> runSpeedTest() async {
    if (speedTesting || live) return;
    setState(() {
      speedTesting = true;
      speedMbps = null;
      speedPing = null;
      speedText = null;
      speedQuality = null;
      speedError = null;
    });
    final client = http.Client();
    try {
      await client.get(Uri.parse('$apiBase/health')).timeout(const Duration(seconds: 15));
      final sw0 = Stopwatch()..start();
      await client.get(Uri.parse('$apiBase/health')).timeout(const Duration(seconds: 15));
      final ping = sw0.elapsedMilliseconds;
      final bytes = List<int>.filled(400000, 65);
      final sw = Stopwatch()..start();
      final r = await client
          .post(
            Uri.parse('$apiBase/api/speedtest'),
            headers: {'Content-Type': 'application/octet-stream', if (Api.token != null) 'Authorization': 'Bearer ${Api.token}'},
            body: bytes,
          )
          .timeout(const Duration(seconds: 40));
      var ms = sw.elapsedMilliseconds - ping;
      if (ms < 50) ms = 50;
      if (r.statusCode != 200) throw ApiError('The server did not take the test (${r.statusCode}).');
      final mbps = 400000 * 8 / (ms / 1000) / 1000000;
      final copies = localMode ? (selected.isEmpty ? 1 : selected.length) : 1;
      // What each quality needs, with sound, for every copy this phone uploads. We ask for 50 percent spare.
      const need = {'high': 3128, 'balanced': 1628, 'low': 928};
      String pick = 'low';
      var enough = false;
      for (final q in ['high', 'balanced', 'low']) {
        if (mbps * 1000 >= need[q]! * copies * 1.5) {
          pick = q;
          enough = true;
          break;
        }
      }
      final name = pick == 'high' ? 'HD' : (pick == 'balanced' ? 'Balanced' : 'Data saver');
      final text = enough
          ? 'Your upload is about ${mbps.toStringAsFixed(1)} Mbps. Best choice now: $name${copies > 1 ? ' (Local mode sends $copies copies)' : ''}.'
          : 'Your upload is only about ${mbps.toStringAsFixed(1)} Mbps. Even Data saver may stutter${copies > 1 ? ' because Local mode sends $copies copies' : ''}. Try another place, or fewer platforms.';
      logEvent('Connection test: ${mbps.toStringAsFixed(2)} Mbps, ping $ping ms, advice $pick');
      debugState['speedTest'] = '${mbps.toStringAsFixed(2)} Mbps, ping $ping ms';
      if (mounted) {
        setState(() {
          speedMbps = mbps;
          speedPing = ping;
          speedText = text;
          speedQuality = pick;
        });
      }
    } catch (e) {
      logEvent('Connection test failed: ${shortText(e, 120)}');
      if (mounted) setState(() => speedError = 'The test could not finish: ${shortText(friendly(e), 140)}');
    } finally {
      client.close();
      if (mounted) setState(() => speedTesting = false);
    }
  }

  Widget speedRow() => Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            onPressed: (live || busy || speedTesting) ? null : runSpeedTest,
            icon: speedTesting
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.speed),
            label: Text(speedTesting ? 'Testing (about 0.4 MB)...' : 'Test my connection'),
          ),
        ),
      );

  Widget speedCard() {
    if (speedText == null && speedError == null) return const SizedBox.shrink();
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final q = speedQuality;
    return SurfaceCard(
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(child: Text(speedError != null ? 'Test failed' : 'Connection test', style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 16))),
          IconButton(onPressed: () => setState(() { speedText = null; speedError = null; }), icon: const Icon(Icons.close, size: 18)),
        ]),
        Padding(padding: const EdgeInsets.only(right: 8), child: Text(speedError ?? speedText ?? '')),
        if (speedPing != null) Padding(padding: const EdgeInsets.only(top: 4), child: Text('Delay to the server: $speedPing ms', style: TextStyle(fontSize: 12, color: muted))),
        Padding(
          padding: const EdgeInsets.only(top: 6, right: 8),
          child: Text('A rough guide from one short test. Your real speed changes from minute to minute.', style: TextStyle(fontSize: 12, color: muted)),
        ),
        if (q != null && q != qualityChoice)
          Padding(
            padding: const EdgeInsets.only(top: 8, right: 8),
            child: FilledButton.tonal(
              onPressed: () {
                AppPrefs.write('quality', q);
                setState(() => qualityChoice = q);
                applyQuality();
              },
              child: Text('Use ${q == 'high' ? 'HD' : (q == 'balanced' ? 'Balanced' : 'Data saver')}'),
            ),
          ),
      ]),
    );
  }

  // Runs every second while live: microphone reminder and data warning.
  void tickChecks() {
    mutedSeconds = muted ? mutedSeconds + 1 : 0;
    if (mutedSeconds == 30) {
      buzz();
      logEvent('Reminder: the microphone has been off for 30 seconds');
    }
    if (dataCapGb > 0 && !capWarned && dataMb >= dataCapGb * 1000) {
      capWarned = true;
      buzz(strong: true);
      logEvent('Data warning: estimate passed $dataCapGb GB');
    }
  }

  String titleForYoutube() {
    final raw = titleCtl.text;
    final hasTokens = raw.contains('{n}') || raw.contains('{date}');
    if (!datedTitle && !hasTokens) return raw;
    const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    final d = DateTime.now();
    final stamp = '${d.day} ${months[d.month - 1]} ${d.year}';
    var base = raw.trim().replaceAll('{n}', '$episode').replaceAll('{date}', stamp);
    if (datedTitle && !raw.contains('{date}')) base = base.isEmpty ? 'Live $stamp' : '$base - $stamp';
    if (base.length > 100) base = base.substring(0, 100);
    return base;
  }

  Future<void> shareTelegram() async {
    final u = shareUrl;
    if (u == null) return;
    try {
      final ok = await launchUrl(Uri.parse('https://t.me/share/url?url=${Uri.encodeComponent(u)}&text=${Uri.encodeComponent('I am live now')}'), mode: LaunchMode.externalApplication);
      if (!ok && mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not open Telegram.')));
    } catch (e) {
      logEvent('Telegram share failed: ${shortText(e, 120)}');
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not open Telegram.')));
    }
  }

  Future<void> copyInvite() async {
    final u = shareUrl;
    if (u == null) return;
    await Clipboard.setData(ClipboardData(text: 'I am live now: $u'));
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Invite message copied.')));
  }

  // Developer line under the live panel (only when developer tools are on).
  Widget devStrip() {
    final s = sessionId;
    final sid = s == null ? '-' : (s.length > 8 ? s.substring(0, 8) : s);
    final copies = localMode ? (selected.isEmpty ? 1 : selected.length) : 1;
    final avg = statMs.isEmpty ? 0 : (statMs.reduce((a, b) => a + b) / statMs.length).round();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Text(
        'DEV  session $sid | ${localMode ? 'local' : 'server'} | ${kbps + 128} kbps x $copies | stats fails $failedChecks, slow $slowChecks | problems ${errorCounter - errorsAtStart} | ytDown $ytDown | status ${liveStatus.isEmpty ? '-' : liveStatus} | api ${statMs.isEmpty ? '-' : statMs.last} ms (avg $avg) | start ${debugState['timeToLiveMs'] ?? '-'} ms | peak $peakViewers',
        style: const TextStyle(fontFamily: 'monospace', fontSize: 11, color: Colors.grey),
      ),
    );
  }

  // ---- flip camera and mute the microphone ----
  Future<void> flipCamera() async {
    try {
      await cam?.switchCamera();
      logEvent('Camera flipped');
    } catch (e) {
      logEvent('Flip camera failed: ${shortText(e, 120)}');
      if (mounted) setState(() => message = 'Could not switch the camera.');
    }
  }

  Future<void> toggleMic() async {
    try {
      await cam?.toggleMute();
      final m = cam == null ? null : await cam!.isMuted;
      if (mounted) setState(() => muted = m ?? !muted);
      logEvent('Microphone ${muted ? 'muted' : 'on'}');
    } catch (e) {
      logEvent('Mute failed: ${shortText(e, 120)}');
      if (mounted) setState(() => message = 'Could not change the microphone.');
    }
  }

  Widget roundButton(IconData icon, VoidCallback? onTap, {bool active = false}) => Material(
        color: active ? Colors.orange : Colors.black54,
        shape: const CircleBorder(),
        child: IconButton(onPressed: onTap, icon: Icon(icon, color: Colors.white), tooltip: null),
      );

  // ---- quality chips on the main screen ----
  Widget qualityRow() => Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: SegmentedButton<String>(
          showSelectedIcon: false,
          segments: const [
            ButtonSegment(value: 'low', label: Text('Data saver')),
            ButtonSegment(value: 'balanced', label: Text('Balanced')),
            ButtonSegment(value: 'high', label: Text('HD')),
          ],
          selected: {qualityChoice},
          onSelectionChanged: live
              ? null
              : (v) {
                  AppPrefs.write('quality', v.first);
                  setState(() => qualityChoice = v.first);
                  applyQuality();
                },
        ),
      );

  // ---- one-tap saved setups on the main screen ----
  Widget setupChips() {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    if (templates.isEmpty) {
      if (selected.isEmpty) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 16, 4),
        child: Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(onPressed: saveSetup, icon: const Icon(Icons.bookmark_add_outlined), label: const Text('Save this as a one-tap setup')),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('MY SETUPS', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, letterSpacing: 1.1, color: muted)),
        const SizedBox(height: 6),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(children: [
            for (final t in templates)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: GestureDetector(
                  onLongPress: () => deleteSetup(t),
                  child: ActionChip(avatar: const Icon(Icons.bolt, size: 18), label: Text('${t['name']}'), onPressed: () => applySetup(t)),
                ),
              ),
          ]),
        ),
      ]),
    );
  }

  // ---- ready check before going live ----
  Future<void> runReadyCheck() async {
    if (checking) return;
    setState(() {
      checking = true;
      readyResults = null;
    });
    final out = <(String, bool, String)>[];
    out.add(('Camera', cam != null, cam != null ? 'Ready.' : 'Not ready yet. Wait a moment.'));
    out.add(('Platforms', selected.isNotEmpty, selected.isEmpty ? 'Pick at least one platform.' : '${selected.length} picked.'));
    var serverOk = false;
    try {
      final r = await http.get(Uri.parse('$apiBase/health')).timeout(const Duration(seconds: 12));
      serverOk = r.statusCode == 200;
      out.add(('Internet and server', serverOk, serverOk ? 'The Screamer server answered.' : 'The Screamer server is not answering (${r.statusCode}).'));
    } catch (_) {
      out.add(('Internet and server', false, 'No internet, or the Screamer server is asleep.'));
    }
    if (serverOk) {
      try {
        final r = await Api.call('GET', '/api/platforms/check');
        final checks = (r['checks'] as List?) ?? [];
        for (final n in selected) {
          Map? k;
          for (final c in checks) {
            if (c is Map && c['platform'] == n) k = c;
          }
          if (k == null) {
            out.add((capFirst(n), false, 'Not connected. Open Platforms.'));
          } else {
            out.add((capFirst(n), k['ok'] == true, '${k['note']}'));
          }
        }
      } catch (e) {
        out.add(('Platform keys', false, shortText(friendly(e), 120)));
      }
    }
    if (localMode) out.add(('Local mode', true, 'After GO LIVE, paste the command in Termux and wait for "Termux is ready".'));
    logEvent('Ready check: ${out.map((e) => '${e.$1}=${e.$2 ? 'ok' : 'PROBLEM'}').join(', ')}');
    if (mounted) {
      setState(() {
        checking = false;
        readyResults = out;
      });
    }
  }

  Widget readyCheckRow() => Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            onPressed: (live || busy || checking) ? null : runReadyCheck,
            icon: checking
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.fact_check_outlined),
            label: Text(checking ? 'Checking...' : 'Ready check'),
          ),
        ),
      );

  Widget readyCard() {
    final res = readyResults;
    if (res == null) return const SizedBox.shrink();
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final allOk = res.every((e) => e.$2);
    return SurfaceCard(
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(child: Text(allOk ? 'Ready to go live' : 'Fix these first', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16, color: allOk ? Colors.green : brandRed))),
          IconButton(onPressed: () => setState(() => readyResults = null), icon: const Icon(Icons.close, size: 18)),
        ]),
        for (final e in res)
          Padding(
            padding: const EdgeInsets.only(top: 6, right: 8),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Icon(e.$2 ? Icons.check_circle : Icons.error, size: 18, color: e.$2 ? Colors.green : brandRed),
              const SizedBox(width: 10),
              Expanded(child: Text.rich(TextSpan(children: [TextSpan(text: '${e.$1}  ', style: const TextStyle(fontWeight: FontWeight.w700)), TextSpan(text: e.$3, style: TextStyle(color: muted))]))),
            ]),
          ),
        Padding(
          padding: const EdgeInsets.only(top: 10, right: 8),
          child: Text('This checks that keys are saved and look right. Only the platform itself can say a key is wrong when you go live.', style: TextStyle(fontSize: 12, color: muted)),
        ),
      ]),
    );
  }

  // ---- error card with a fix button ----
  (String, VoidCallback)? errorAction(String l) {
    if (l.contains('platforms tab') || l.contains('connect a platform') || l.contains('stream key') || l.contains('streampackerror') || l.contains('not connected')) {
      return ('Open Platforms', () {
        setState(() => message = null);
        requestedTab.value = 1;
      });
    }
    if (l.contains('permission')) return ('Open Android settings', () => openAppSettings());
    if (!live && (l.contains('failed to connect') || l.contains('could not connect') || l.contains('no internet') || l.contains('took too long') || l.contains('could not reconnect') || l.contains('not answering'))) {
      return ('Try again', () {
        setState(() => message = null);
        goLive();
      });
    }
    return null;
  }

  Widget errorCard() {
    final raw = message ?? '';
    final text = shortText(friendly(raw), 400);
    final l = '${raw.toLowerCase()} ${text.toLowerCase()}';
    final isNote = l.startsWith('test stream') || l.contains('trying to reconnect');
    final act = isNote ? null : errorAction(l);
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return SurfaceCard(
      padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(padding: const EdgeInsets.only(top: 2), child: Icon(isNote ? Icons.info_outline : Icons.error_outline, size: 20, color: isNote ? muted : brandRed)),
          const SizedBox(width: 10),
          Expanded(child: Text(text, style: TextStyle(color: isNote ? null : brandRed))),
          IconButton(visualDensity: VisualDensity.compact, onPressed: () => setState(() => message = null), icon: const Icon(Icons.close, size: 18)),
        ]),
        if (act != null)
          Padding(
            padding: const EdgeInsets.only(top: 8, right: 8),
            child: FilledButton.tonal(onPressed: act.$2, child: Text(act.$1)),
          ),
      ]),
    );
  }

  Widget pill(String text, Color bg, {IconData? icon}) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(20)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (icon != null) Icon(icon, size: 14, color: Colors.white),
          if (icon != null) const SizedBox(width: 4),
          Text(text, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700, fontSize: 12)),
        ]),
      );

  Widget previewCard() => ClipRRect(
        borderRadius: BorderRadius.circular(22),
        child: Container(
          color: Colors.black,
          child: Stack(fit: StackFit.expand, children: [
            preview(),
            if (live)
              Positioned(
                top: 12,
                left: 12,
                right: 12,
                child: Wrap(spacing: 8, runSpacing: 6, children: [
                  pill('LIVE  ${fmtDuration(seconds)}', brandRed, icon: Icons.circle),
                  pill('${fmtNum(liveStats['totalViewers'] ?? 0)} watching', Colors.black54, icon: Icons.visibility_outlined),
                  pill('${fmtNum(likesAndFollows)} likes & follows', Colors.black54, icon: Icons.favorite_border),
                  pill('${fmtNum(commentsSeen)} comments', Colors.black54, icon: Icons.chat_bubble_outline),
                  if (muted) pill('MIC OFF', Colors.orange, icon: Icons.mic_off),
                ]),
              ),
            Positioned(
              bottom: 8,
              right: 8,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                if (live) roundButton(muted ? Icons.mic_off : Icons.mic, cam == null ? null : toggleMic, active: muted),
                const SizedBox(width: 6),
                roundButton(Icons.cameraswitch, (cam == null || busy) ? null : flipCamera),
              ]),
            ),
          ]),
        ),
      );

  Widget platformPicker() => Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: connected.isEmpty
            ? SurfaceCard(
                margin: EdgeInsets.zero,
                padding: const EdgeInsets.all(16),
                child: Text('Connect a platform first. Open the Platforms tab.', style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant)),
              )
            : LayoutBuilder(builder: (context, box) {
                final w = (box.maxWidth - 16) / 3;
                return Wrap(spacing: 8, runSpacing: 8, children: [
                  for (final n in connected)
                    PlatformTile(
                      name: n,
                      width: w,
                      selected: selected.contains(n),
                      enabled: !live,
                      onTap: () {
                        setState(() => selected.contains(n) ? selected.remove(n) : selected.add(n));
                        autoShape();
                      },
                    ),
                ]);
              }),
      );

  Widget optionsCard() {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final summary = '${shape == 'tall' ? 'Tall' : 'Wide'}${localMode ? ' · Local mode' : ''}';
    return SurfaceCard(
      child: Column(children: [
        InkWell(
          borderRadius: BorderRadius.circular(18),
          onTap: () => setState(() => optionsOpen = !optionsOpen),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Row(children: [
              Icon(Icons.tune, size: 20, color: muted),
              const SizedBox(width: 12),
              const Text('Options', style: TextStyle(fontWeight: FontWeight.w700)),
              const Spacer(),
              Text(summary, style: TextStyle(color: muted, fontSize: 13)),
              const SizedBox(width: 4),
              Icon(optionsOpen ? Icons.expand_less : Icons.expand_more, color: muted),
            ]),
          ),
        ),
        if (optionsOpen) ...[
          shapePicker(),
          if (connected.contains('youtube'))
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: TextField(
                controller: titleCtl,
                maxLength: 90,
                decoration: const InputDecoration(labelText: 'YouTube title (optional)', helperText: 'Only YouTube takes a title from Screamer. Tip: {n} becomes the episode number, {date} becomes today.'),
              ),
            ),
          if (connected.contains('youtube') && recentTitles.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
              child: Wrap(spacing: 8, runSpacing: 0, children: [
                for (final t in recentTitles) ActionChip(avatar: const Icon(Icons.history, size: 16), label: Text(shortText(t, 26)), onPressed: () => setState(() => titleCtl.text = t)),
              ]),
            ),
          if (connected.contains('youtube'))
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Text('YouTube privacy', style: TextStyle(fontWeight: FontWeight.w700)),
                const SizedBox(height: 6),
                SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(value: 'public', label: Text('Public')),
                    ButtonSegment(value: 'unlisted', label: Text('Unlisted')),
                    ButtonSegment(value: 'private', label: Text('Private')),
                  ],
                  selected: {ytPrivacy},
                  onSelectionChanged: live
                      ? null
                      : (v) {
                          AppPrefs.write('ytPrivacy', v.first);
                          setState(() => ytPrivacy = v.first);
                        },
                ),
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text('Used when Screamer creates the YouTube broadcast. If one is already waiting in YouTube Studio, it keeps its own setting.', style: Theme.of(context).textTheme.bodySmall),
                ),
              ]),
            ),
          if (connected.contains('youtube'))
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  onPressed: (live || busy) ? null : runTest,
                  icon: const Icon(Icons.science_outlined),
                  label: const Text('Test stream (60 s, unlisted)'),
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
              for (final t in templates)
                GestureDetector(
                  onLongPress: () => deleteSetup(t),
                  child: ActionChip(avatar: const Icon(Icons.bookmark, size: 16), label: Text('${t['name']}'), onPressed: () => applySetup(t)),
                ),
              TextButton.icon(onPressed: saveSetup, icon: const Icon(Icons.add), label: const Text('Save setup')),
              if (templates.isNotEmpty) Text('Hold a saved setup to delete it.', style: Theme.of(context).textTheme.bodySmall),
            ]),
          ),
          const Divider(height: 24),
          SwitchListTile(
            title: const Text('3-2-1 countdown'),
            subtitle: const Text('A short countdown before you go live. You can cancel it.'),
            value: countdownOn,
            onChanged: (v) {
              AppPrefs.write('countdown', v ? '1' : '0');
              setState(() => countdownOn = v);
            },
          ),
          SwitchListTile(
            title: const Text('Spam shield'),
            subtitle: const Text('Hides links and "buy followers" messages in the chat on your live screen. Nothing is deleted on the platforms.'),
            value: spamShield,
            onChanged: (v) {
              AppPrefs.write('spamShield', v ? '1' : '0');
              setState(() => spamShield = v);
            },
          ),
          SwitchListTile(
            title: const Text('TikTok-style live screen'),
            subtitle: const Text('Chat over your picture, buttons on the side. If the picture ever freezes while live, turn this off.'),
            value: newLive,
            onChanged: live
                ? null
                : (v) {
                    AppPrefs.write('newLive', v ? '1' : '0');
                    setState(() => newLive = v);
                  },
          ),
          if (connected.contains('youtube'))
            SwitchListTile(
              title: const Text('Add today\'s date to the YouTube title'),
              subtitle: const Text('For example: My show - 20 Dec 2026'),
              value: datedTitle,
              onChanged: (v) {
                AppPrefs.write('datedTitle', v ? '1' : '0');
                setState(() => datedTitle = v);
              },
            ),
          if (connected.contains('youtube'))
            ListTile(
              leading: const Icon(Icons.tag),
              title: const Text('Next episode number'),
              subtitle: const Text('Used when your YouTube title has {n}'),
              trailing: Text('$episode', style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 16)),
              onTap: editEpisode,
            ),
          SwitchListTile(
            title: const Text('My checklist before going live'),
            subtitle: const Text('Tick your own list (lights, charger, Do Not Disturb) first.'),
            value: checklistOn,
            onChanged: (v) {
              AppPrefs.write('checklistOn', v ? '1' : '0');
              setState(() => checklistOn = v);
            },
          ),
          if (checklistOn) ListTile(leading: const Icon(Icons.checklist), title: const Text('Edit my checklist'), subtitle: Text('${checklist.length} items'), onTap: editChecklist),
          SwitchListTile(
            title: const Text('Ask before stopping'),
            subtitle: const Text('Stops you ending the stream by accident.'),
            value: confirmStopOn,
            onChanged: (v) {
              AppPrefs.write('confirmStop', v ? '1' : '0');
              setState(() => confirmStopOn = v);
            },
          ),
          SwitchListTile(
            title: const Text('Vibrate on start and on problems'),
            subtitle: const Text('Needs touch vibration switched on in your phone settings.'),
            value: vibrateOn,
            onChanged: (v) {
              AppPrefs.write('vibrate', v ? '1' : '0');
              setState(() => vibrateOn = v);
            },
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Stop automatically', style: TextStyle(fontWeight: FontWeight.w700)),
              const SizedBox(height: 6),
              SegmentedButton<int>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(value: 0, label: Text('Off')),
                  ButtonSegment(value: 30, label: Text('30 min')),
                  ButtonSegment(value: 60, label: Text('1 hour')),
                  ButtonSegment(value: 120, label: Text('2 hours')),
                ],
                selected: {autoStopMin},
                onSelectionChanged: (v) {
                  AppPrefs.write('autoStop', '${v.first}');
                  setState(() => autoStopMin = v.first);
                },
              ),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Warn me about data', style: TextStyle(fontWeight: FontWeight.w700)),
              const SizedBox(height: 6),
              SegmentedButton<int>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(value: 0, label: Text('Off')),
                  ButtonSegment(value: 1, label: Text('1 GB')),
                  ButtonSegment(value: 2, label: Text('2 GB')),
                  ButtonSegment(value: 5, label: Text('5 GB')),
                ],
                selected: {dataCapGb},
                onSelectionChanged: (v) {
                  AppPrefs.write('dataCap', '${v.first}');
                  setState(() => dataCapGb = v.first);
                },
              ),
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text('Warns you once, with a vibration. The stream keeps running. The number is an estimate.', style: Theme.of(context).textTheme.bodySmall),
              ),
            ]),
          ),
          ListTile(
            leading: const Icon(Icons.sticky_note_2_outlined),
            title: const Text('My notes'),
            subtitle: Text(notes.isEmpty ? 'Talking points you can open while live' : shortText(notes, 60), maxLines: 1, overflow: TextOverflow.ellipsis),
            onTap: editNotes,
          ),
          SwitchListTile(
            title: const Text('Local mode (free, uses Termux)'),
            subtitle: const Text('Uses your phone as the relay. Uploads the video once per platform.'),
            value: localMode,
            onChanged: live
                ? null
                : (v) {
                    AppPrefs.write('local', v ? '1' : '0');
                    setState(() => localMode = v);
                  },
          ),
        ],
      ]),
    );
  }

  Widget statBox(String value, String label, {Color? color}) => Expanded(
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 6),
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surface,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: Theme.of(context).colorScheme.outlineVariant),
          ),
          child: Column(children: [
            Text(value, style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: color)),
            const SizedBox(height: 2),
            Text(label, style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant), textAlign: TextAlign.center),
          ]),
        ),
      );

  Widget livePanel() {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final problems = errorCounter - errorsAtStart;
    return Column(children: [
      toolsCard(),
      if (ytDown)
        SurfaceCard(
          padding: const EdgeInsets.all(14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('YouTube is not receiving your video', style: TextStyle(color: brandRed, fontWeight: FontWeight.w800, fontSize: 16)),
            const SizedBox(height: 4),
            Text('Your viewers may see nothing. Try restarting the stream.', style: TextStyle(color: muted)),
            const SizedBox(height: 10),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: brandRed, foregroundColor: Colors.white),
              onPressed: reconnecting ? null : reconnect,
              child: Text(reconnecting ? 'Restarting...' : 'Restart stream'),
            ),
          ]),
        ),
      SurfaceCard(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Column(children: [
          for (final n in selected)
            Builder(builder: (context) {
              final st = platformState(n);
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Padding(padding: const EdgeInsets.only(top: 4), child: Icon(Icons.circle, size: 10, color: st.$2)),
                  const SizedBox(width: 10),
                  Text(capFirst(n), style: const TextStyle(fontWeight: FontWeight.w700)),
                  const SizedBox(width: 12),
                  Expanded(child: Text(st.$1, maxLines: 2, overflow: TextOverflow.ellipsis, textAlign: TextAlign.right, style: TextStyle(color: st.$2, fontSize: 13))),
                ]),
              );
            }),
        ]),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: Row(children: [
          statBox(dataUsed, 'data used'),
          const SizedBox(width: 8),
          statBox(dataPerMinute, 'MB per min'),
          const SizedBox(width: 8),
          statBox('$problems', 'problems', color: problems > 0 ? Colors.orange : null),
        ]),
      ),
      if (weakNetwork)
        SurfaceCard(
          padding: const EdgeInsets.all(14),
          child: const Text('Weak connection: the stream may stop. Move closer to the router, or choose Data saver in Account.', style: TextStyle(color: Colors.orange)),
        ),
      if (capWarned)
        SurfaceCard(
          padding: const EdgeInsets.all(14),
          child: Text('Data warning: about $dataUsed used so far (estimate). You asked to be warned at $dataCapGb GB. The stream keeps running.', style: const TextStyle(color: Colors.orange)),
        ),
      if (mutedSeconds >= 30)
        SurfaceCard(
          padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
          child: Row(children: [
            Expanded(child: Text('Your microphone has been off for ${fmtDuration(mutedSeconds)}.', style: const TextStyle(color: Colors.orange))),
            TextButton(onPressed: cam == null ? null : toggleMic, child: const Text('Turn on')),
          ]),
        ),
      if (shareUrl != null)
        SurfaceCard(
          child: ListTile(
            leading: const Icon(Icons.link),
            title: const Text('Copy YouTube link'),
            onTap: () async {
              await Clipboard.setData(ClipboardData(text: shareUrl!));
              if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Link copied.')));
            },
          ),
        ),
      if (shareUrl != null)
        SurfaceCard(
          child: ListTile(
            leading: const Icon(Icons.share),
            title: const Text('Share to WhatsApp'),
            onTap: shareWhatsApp,
          ),
        ),
      if (shareUrl != null)
        SurfaceCard(
          child: Column(children: [
            ListTile(leading: const Icon(Icons.send_outlined), title: const Text('Share to Telegram'), onTap: shareTelegram),
            ListTile(leading: const Icon(Icons.copy_all_outlined), title: const Text('Copy invite message'), subtitle: const Text('"I am live now: link"'), onTap: copyInvite),
          ]),
        ),
      viewersCard(),
      chatCard(),
      SurfaceCard(
        child: ListTile(
          leading: const Icon(Icons.sticky_note_2_outlined),
          title: const Text('My notes'),
          subtitle: Text(notes.isEmpty ? 'Tap to write talking points' : shortText(notes, 60), maxLines: 1, overflow: TextOverflow.ellipsis),
          onTap: editNotes,
        ),
      ),
      if (autoStopMin > 0)
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
          child: Text('Stops by itself in ${fmtDuration(autoStopLeft)}', textAlign: TextAlign.center, style: TextStyle(color: muted, fontSize: 12)),
        ),
      ValueListenableBuilder<bool>(
        valueListenable: devMode,
        builder: (context, on, _) => on ? devStrip() : const SizedBox.shrink(),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
        child: Text(
          livePlatforms.isEmpty
              ? 'Viewer counts show for YouTube and Twitch when connected automatically, and for Rumble once you paste its API URL.'
              : 'Viewers ${fmtNum(liveStats['totalViewers'] ?? 0)}   Likes ${fmtNum(liveStats['totalLikes'] ?? 0)}   Comments ${fmtNum(liveStats['totalComments'] ?? 0)}',
          textAlign: TextAlign.center,
          style: TextStyle(color: muted, fontSize: 12),
        ),
      ),
      if (localMode)
        Padding(padding: const EdgeInsets.fromLTRB(20, 0, 20, 8), child: Text('Live through Termux. Check Termux for errors.', textAlign: TextAlign.center, style: TextStyle(color: muted, fontSize: 12))),
      if (!localMode && liveStatus == 'phone_dropped')
        const Padding(padding: EdgeInsets.fromLTRB(20, 0, 20, 8), child: Text('Connection lost. Waiting for your phone...', textAlign: TextAlign.center)),
    ]);
  }

  // Everything under the camera that scrolls.
  List<Widget> panel() => [
        if (live) livePanel() else ...[setupChips(), platformPicker(), qualityRow(), readyCheckRow(), readyCard(), speedRow(), speedCard(), optionsCard()],
        if (message != null) errorCard(),
      ];

  // Pinned at the bottom: the last stream line and the big button.
  // Interview room: the server makes a private room, the guest joins from a link in their browser, and the room is
  // mixed into one picture and sent to the platforms you picked. You open your own side in the phone browser.
  Future<void> startInterview() async {
    if (selected.isEmpty) {
      setState(() => message = 'Pick at least one platform first, then tap Interview.');
      return;
    }
    setState(() => busy = true);
    try {
      final r = await Api.call('POST', '/api/interview/start', {'platforms': selected.toList()});
      if (!mounted) return;
      final hostUrl = '${r['hostUrl']}';
      final guestUrl = '${r['guestUrl']}';
      final left = '${r['minutesLeft'] ?? '?'}';
      await showDialog<void>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('Interview room ready'),
          content: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Free interview minutes left this month: $left.', style: const TextStyle(fontSize: 13)),
              const SizedBox(height: 10),
              const Text('1. Send your guest this link. They open it in their phone browser, type a name and tap Join.'),
              const SizedBox(height: 6),
              SelectableText(guestUrl, style: const TextStyle(fontSize: 12)),
              const SizedBox(height: 10),
              const Text('2. Open your own room. Keep that page on screen while you are live, because your camera pauses if you switch apps.'),
              const SizedBox(height: 10),
              const Text('3. In your room, tap Go live now when your guest has joined.'),
            ]),
          ),
          actions: [
            TextButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: guestUrl));
                if (c.mounted) ScaffoldMessenger.of(c).showSnackBar(const SnackBar(content: Text('Guest link copied.')));
              },
              child: const Text('Copy guest link'),
            ),
            TextButton(
              onPressed: () => launchUrl(Uri.parse('https://wa.me/?text=${Uri.encodeComponent('Join my interview: $guestUrl')}'), mode: LaunchMode.externalApplication),
              child: const Text('Send on WhatsApp'),
            ),
            FilledButton(
              onPressed: () {
                launchUrl(Uri.parse(hostUrl), mode: LaunchMode.externalApplication);
                Navigator.pop(c);
              },
              child: const Text('Open my room'),
            ),
          ],
        ),
      );
    } catch (e) {
      if (mounted) setState(() => message = shortText(friendly(e), 200));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Widget bottomBar() {
    String? lastLine;
    if (!live && streamLog.isNotEmpty) {
      final last = streamLog.last;
      final at = DateTime.tryParse('${last['at']}');
      lastLine = 'Last stream: ${at == null ? '-' : fmtWhen(at.toLocal())}, ${fmtDuration(((last['secs'] as num?) ?? 0).toInt())}';
      var weekCount = 0, weekSecs = 0;
      final nowT = DateTime.now();
      for (final r in streamLog) {
        final when = DateTime.tryParse('${r['at']}');
        if (when != null && nowT.difference(when).inDays < 7) {
          weekCount++;
          weekSecs += ((r['secs'] as num?) ?? 0).toInt();
        }
      }
      lastLine = '$lastLine\nThis week: $weekCount stream${weekCount == 1 ? '' : 's'}, ${fmtHM(weekSecs)}';
    }
    final disabled = busy || cam == null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        if (lastLine != null)
          Padding(padding: const EdgeInsets.only(bottom: 8), child: Text(lastLine, style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant))),
        SizedBox(
          width: double.infinity,
          height: 58,
          child: live
              ? OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: brandRed,
                    side: const BorderSide(color: brandRed, width: 2),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                  ),
                  onPressed: disabled ? null : askStop,
                  icon: const Icon(Icons.stop_circle_outlined),
                  label: const Text('STOP', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, letterSpacing: 1)),
                )
              : FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: brandRed,
                    foregroundColor: Colors.white,
                    elevation: 6,
                    shadowColor: brandRed.withAlpha(120),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                  ),
                  onPressed: disabled ? null : goLive,
                  icon: const Icon(Icons.sensors),
                  label: const Text('GO LIVE', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, letterSpacing: 1)),
                ),
        ),
        if (!live) TextButton.icon(onPressed: busy ? null : startInterview, icon: const Icon(Icons.people_outline), label: const Text('Interview with a guest')),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final landscape = MediaQuery.of(context).orientation == Orientation.landscape;
    if (landscape) {
      return Row(children: [
        Expanded(child: Padding(padding: const EdgeInsets.all(12), child: previewCard())),
        SizedBox(
          width: 340,
          child: Column(children: [
            Expanded(child: SingleChildScrollView(child: Column(children: panel()))),
            bottomBar(),
          ]),
        ),
      ]);
    }
    if (newLive) return tallStage();
    // The picture keeps a fixed height, the middle scrolls, and the button stays pinned at the bottom.
    return Column(children: [
      Expanded(
        child: SingleChildScrollView(
          child: Column(children: [
            Padding(padding: const EdgeInsets.fromLTRB(16, 4, 16, 14), child: SizedBox(height: 250, child: previewCard())),
            ...panel(),
          ]),
        ),
      ),
      bottomBar(),
    ]);
  }
}

// The Screamer mark: white S on dark with one red dot.
class ScreamerMark extends StatelessWidget {
  final double size;
  const ScreamerMark({super.key, this.size = 30});

  @override
  Widget build(BuildContext context) => SizedBox(
        width: size,
        height: size,
        child: Stack(children: [
          Container(
            alignment: Alignment.center,
            decoration: BoxDecoration(color: const Color(0xFF12141C), borderRadius: BorderRadius.circular(size * 0.22), border: Border.all(color: Colors.white24)),
            child: Text('S', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w900, fontSize: size * 0.7)),
          ),
          Positioned(
            left: size * 0.08,
            top: size * 0.08,
            child: Container(width: size * 0.2, height: size * 0.2, decoration: const BoxDecoration(color: Color(0xFFFF3B3B), shape: BoxShape.circle)),
          ),
        ]),
      );
}

// ---- v27: platform colours, logos and the glowing card look ----
Color platformColor(String name) {
  switch (name.toLowerCase()) {
    case 'youtube':
      return const Color(0xFFFF0033);
    case 'twitch':
      return const Color(0xFF9146FF);
    case 'kick':
      return const Color(0xFF53FC18);
    case 'facebook':
      return const Color(0xFF1877F2);
    case 'rumble':
      return const Color(0xFF85C742);
    case 'x':
    case 'twitter':
      return const Color(0xFFE7E9EA);
    case 'tiktok':
      return const Color(0xFF25F4EE);
    case 'instagram':
      return const Color(0xFFE1306C);
    case 'linkedin':
      return const Color(0xFF0A66C2);
    default:
      return const Color(0xFF7C4DFF);
  }
}

int viewersOf(Map p) {
  final v = p['viewers'];
  return v is num ? v.toInt() : (int.tryParse('$v') ?? 0);
}

// The real brand marks, from the Simple Icons set. LinkedIn is not in that set, so it keeps a letter badge.
IconData? brandIcon(String n) {
  switch (n) {
    case 'youtube':
      return SimpleIcons.youtube;
    case 'twitch':
      return SimpleIcons.twitch;
    case 'kick':
      return SimpleIcons.kick;
    case 'rumble':
      return SimpleIcons.rumble;
    case 'tiktok':
      return SimpleIcons.tiktok;
    case 'instagram':
      return SimpleIcons.instagram;
    case 'facebook':
      return SimpleIcons.facebook;
    case 'x':
    case 'twitter':
      return SimpleIcons.x;
  }
  return null;
}

class PlatformLogo extends StatelessWidget {
  final String name;
  final double size;
  const PlatformLogo({super.key, required this.name, this.size = 36});

  @override
  Widget build(BuildContext context) {
    final n = name.toLowerCase();
    final icon = brandIcon(n);
    final white = n == 'x' || n == 'twitter' || n == 'tiktok';
    final tint = white ? Colors.white : platformColor(n);
    Widget glyph;
    if (icon != null) {
      glyph = Icon(icon, color: tint, size: size * 0.62);
    } else {
      final t = n == 'linkedin' ? 'in' : (n.isEmpty ? '?' : n[0].toUpperCase());
      glyph = Text(t, style: TextStyle(color: tint, fontWeight: FontWeight.w900, fontSize: size * 0.46));
    }
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(color: const Color(0xFF1B1B2A), borderRadius: BorderRadius.circular(size * 0.28), border: Border.all(color: tint.withAlpha(70))),
      child: glyph,
    );
  }
}

class GlowCard extends StatelessWidget {
  final Widget child;
  final Color glow;
  final EdgeInsets padding;
  const GlowCard({super.key, required this.child, this.glow = const Color(0xFF7C4DFF), this.padding = const EdgeInsets.all(14)});

  @override
  Widget build(BuildContext context) => Container(
        padding: padding,
        decoration: BoxDecoration(
          gradient: const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [Color(0xFF1B1F3B), Color(0xFF12141C)]),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: glow.withAlpha(90)),
          boxShadow: [BoxShadow(color: glow.withAlpha(50), blurRadius: 18)],
        ),
        child: child,
      );
}

// One bar showing each platform's share of the viewers.
Widget shareBar(List platforms) {
  final items = <(String, int)>[];
  for (final p in platforms) {
    if (p is Map) items.add(('${p['name']}', viewersOf(p)));
  }
  var total = 0;
  for (final it in items) {
    total += it.$2;
  }
  if (items.isEmpty || total <= 0) return const SizedBox.shrink();
  return ClipRRect(
    borderRadius: BorderRadius.circular(8),
    child: SizedBox(
      height: 10,
      child: Row(children: [
        for (final it in items)
          if (it.$2 > 0) Expanded(flex: it.$2, child: Container(color: platformColor(it.$1))),
      ]),
    ),
  );
}

// A small line graph (used for viewers over time).
class SparkPainter extends CustomPainter {
  final List<int> values;
  final Color color;
  SparkPainter(this.values, this.color);

  @override
  void paint(Canvas canvas, Size size) {
    if (values.length < 2) return;
    var maxV = 1;
    for (final v in values) {
      if (v > maxV) maxV = v;
    }
    final path = Path();
    for (var i = 0; i < values.length; i++) {
      final x = size.width * i / (values.length - 1);
      final y = size.height - (size.height - 6) * values[i] / maxV - 3;
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant SparkPainter oldDelegate) => true;
}

// One feed of chat messages from every platform you are live on. Polls only while this tab is open.
class ChatScreen extends StatefulWidget {
  final bool active;
  const ChatScreen({super.key, required this.active});
  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final List<Map<String, dynamic>> messages = [];
  int next = 0;
  Timer? timer;
  String? error;
  List<String> sources = [];
  final replyCtl = TextEditingController();
  bool sending = false;
  List<String> quick = ['Thanks for watching!', 'Welcome, glad you are here!', 'Follow so you do not miss the next one!'];

  Future<void> loadQuick() async {
    try {
      final raw = await AppPrefs.read('quickReplies');
      if (raw != null && raw.isNotEmpty) {
        final list = (jsonDecode(raw) as List).map((e) => '$e').toList();
        if (mounted) setState(() => quick = list);
      }
    } catch (_) {}
  }

  Future<void> saveQuick() async => AppPrefs.write('quickReplies', jsonEncode(quick));

  Future<void> addQuick() async {
    final ctl = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('New quick reply'),
        content: TextField(controller: ctl, maxLength: 120, autofocus: true, decoration: const InputDecoration(hintText: 'For example: Thanks for the follow!')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(c, ctl.text.trim()), child: const Text('Save')),
        ],
      ),
    );
    if (text != null && text.isNotEmpty && mounted) {
      setState(() => quick = [...quick, text].take(8).toList());
      await saveQuick();
    }
  }

  Future<void> sendReply() async {
    final text = replyCtl.text.trim();
    if (text.isEmpty) return;
    if (await sendText(text) && mounted) replyCtl.clear();
  }

  Future<bool> sendText(String text) async {
    if (text.isEmpty || sending) return false;
    setState(() => sending = true);
    try {
      await Api.call('POST', '/api/chat/reply', {'text': text});
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Sent to YouTube chat.')));
      return true;
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(shortText(friendly(e), 160))));
      return false;
    } finally {
      if (mounted) setState(() => sending = false);
    }
  }

  @override
  void initState() {
    super.initState();
    loadQuick();
    if (widget.active) start();
  }

  @override
  void didUpdateWidget(ChatScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) start();
    if (!widget.active && oldWidget.active) timer?.cancel();
  }

  void start() {
    timer?.cancel();
    fetch();
    timer = Timer.periodic(const Duration(seconds: 4), (_) => fetch());
  }

  Future<void> fetch() async {
    try {
      final r = await Api.call('GET', '/chat?since=$next');
      final list = (r['messages'] as List?) ?? [];
      if (!mounted) return;
      setState(() {
        for (final m in list) {
          messages.add(Map<String, dynamic>.from(m as Map));
        }
        if (messages.length > 200) messages.removeRange(0, messages.length - 200);
        next = (r['next'] as num?)?.toInt() ?? next;
        sources = ((r['sources'] as List?) ?? []).map((x) => x.toString()).toList();
        error = null;
      });
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    }
  }

  @override
  void dispose() {
    replyCtl.dispose();
    timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(children: [
        if (error != null) Padding(padding: const EdgeInsets.all(8), child: Text(error!, style: const TextStyle(color: Colors.red))),
        Expanded(
          child: messages.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      sources.isEmpty
                          ? 'Chat from YouTube and Twitch shows up here once you connect them automatically on the Platforms tab. Rumble chat shows once you add its API URL.'
                          : 'No messages yet. Chat from ${sources.join(' and ')} will appear here.',
                      textAlign: TextAlign.center,
                    ),
                  ),
                )
              : ListView.builder(
                  reverse: true,
                  itemCount: messages.length,
                  itemBuilder: (c, i) {
                    final m = messages[messages.length - 1 - i];
                    return ListTile(
                      dense: true,
                      title: Text('${m['author']}'),
                      subtitle: Text('${m['text']}'),
                      trailing: Text('${m['platform']}', style: const TextStyle(fontSize: 11)),
                    );
                  },
                ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(children: [
                  for (final q in quick)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: GestureDetector(
                        onLongPress: () async {
                          setState(() => quick = quick.where((x) => x != q).toList());
                          await saveQuick();
                        },
                        child: ActionChip(label: Text(shortText(q, 30)), onPressed: sending ? null : () => sendText(q)),
                      ),
                    ),
                  ActionChip(avatar: const Icon(Icons.add, size: 16), label: const Text('Add'), onPressed: addQuick),
                ]),
              ),
              Row(children: [
              Expanded(
                child: TextField(
                  controller: replyCtl,
                  maxLength: 200,
                  decoration: const InputDecoration(hintText: 'Reply in YouTube chat', counterText: ''),
                  onSubmitted: (_) => sendReply(),
                ),
              ),
              IconButton(onPressed: sending ? null : sendReply, icon: const Icon(Icons.send)),
              ]),
            ]),
          ),
        ),
      ]);
}

// Your account: plan, legal pages, copy of your data, delete account, sign out.
class AccountScreen extends StatefulWidget {
  final VoidCallback onSignOut;
  const AccountScreen({super.key, required this.onSignOut});
  @override
  State<AccountScreen> createState() => _AccountScreenState();
}

class _AccountScreenState extends State<AccountScreen> {
  String email = '';
  String tier = '';
  String quality = 'balanced';
  String sound = 'standard';
  String? error;
  bool buying = false;
  static bool _rcReady = false;
  int devTaps = 0;

  @override
  void initState() {
    super.initState();
    load();
    AppPrefs.read('sound').then((v) {
      if (mounted && v != null) setState(() => sound = v);
    });
    AppPrefs.read('quality').then((v) {
      if (mounted && v != null) setState(() => quality = v);
    });
  }

  // Links RevenueCat to this Screamer user, so the server knows who paid.
  Future<void> setupPurchases(String userId) async {
    try {
      if (!_rcReady) {
        await Purchases.configure(PurchasesConfiguration('test_snbduyAplVQABUdYePOKugxLKkm'));
        _rcReady = true;
      }
      await Purchases.logIn(userId);
    } catch (e) {
      // Purchases are optional; the rest of the app works without them.
    }
  }

  Future<void> upgrade() async {
    if (buying) return;
    setState(() => buying = true);
    try {
      final offerings = await Purchases.getOfferings();
      final packages = offerings.current?.availablePackages ?? [];
      if (packages.isEmpty) {
        say('No plans are available yet.');
        return;
      }
      if (!mounted) return;
      final pick = await showDialog<Package>(
        context: context,
        builder: (c) => SimpleDialog(
          title: const Text('Go Pro'),
          children: [
            for (final p in packages)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(c, p),
                child: Text('${p.storeProduct.title}  -  ${p.storeProduct.priceString}'),
              ),
          ],
        ),
      );
      if (pick == null) return;
      await Purchases.purchasePackage(pick);
      say('Thank you! Activating Pro...');
      for (var i = 0; i < 5 && tier != 'pro'; i++) {
        await Future.delayed(const Duration(seconds: 2));
        await load();
      }
    } on PlatformException catch (e) {
      final code = PurchasesErrorHelper.getErrorCode(e);
      if (code != PurchasesErrorCode.purchaseCancelledError) say('Purchase failed: ${e.message}');
    } catch (e) {
      say('Purchase failed: $e');
    } finally {
      if (mounted) setState(() => buying = false);
    }
  }

  Future<void> load() async {
    try {
      final r = await Api.call('GET', '/me');
      if (mounted) {
        setState(() {
          email = r['email']?.toString() ?? '';
          tier = r['tier']?.toString() ?? '';
          error = null;
        });
        final id = r['id']?.toString();
        if (id != null && id.isNotEmpty) setupPurchases(id);
      }
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    }
  }

  void say(String text) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  Future<void> open(String path) async {
    try {
      await launchUrl(Uri.parse('$apiBase$path'), mode: LaunchMode.externalApplication);
    } catch (e) {
      say(e.toString());
    }
  }

  Future<void> testPush() async {
    try {
      final r = await Api.call('POST', '/devices/test');
      say(r['ok'] == true ? 'Test message sent. It should arrive in a few seconds.' : '${r['reason'] ?? 'Could not send.'}');
    } catch (e) {
      say(e.toString());
    }
  }

  Future<void> showHistory() async {
    try {
      final r = await Api.call('GET', '/streams');
      final list = (r['streams'] as List?) ?? [];
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('My past streams'),
          content: SizedBox(
            width: double.maxFinite,
            child: list.isEmpty
                ? const Text('No streams yet. Streams in Local mode are not recorded.')
                : ListView(shrinkWrap: true, children: [
                    for (final s in list)
                      ListTile(
                        dense: true,
                        title: Text(fmtWhen(DateTime.parse('${s['startedAt']}').toLocal())),
                        subtitle: Text('${((s['platforms'] as List?) ?? []).join(', ')}  |  ${fmtDuration((s['durationSeconds'] as num?)?.toInt() ?? 0)}'),
                      ),
                  ]),
          ),
          actions: [TextButton(onPressed: () => Navigator.pop(c), child: const Text('Close'))],
        ),
      );
    } catch (e) {
      say(e.toString());
    }
  }

  Future<void> export() async {
    try {
      final r = await Api.call('GET', '/me/export');
      final streams = (r['streams'] as List?)?.length ?? 0;
      final platforms = (r['connectedPlatforms'] as List?)?.length ?? 0;
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('Your data'),
          content: Text('Account: ${r['account']?['email']}\nConnected platforms: $platforms\nStreams on record: $streams\n\nStream keys and sign-in tokens are stored encrypted and are never included.'),
          actions: [TextButton(onPressed: () => Navigator.pop(c), child: const Text('Close'))],
        ),
      );
    } catch (e) {
      say(e.toString());
    }
  }

  Future<void> deleteAccount() async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Delete account?'),
        content: const Text('This permanently removes your account, saved stream keys, sign-in tokens and history. It cannot be undone.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Delete everything')),
        ],
      ),
    );
    if (sure != true) return;
    try {
      await Api.call('DELETE', '/auth/account');
      widget.onSignOut();
    } catch (e) {
      say(e.toString());
    }
  }

  Future<void> showTextDialog(String title, String text, {List<Widget> extra = const []}) => showDialog<void>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(title),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(child: SelectableText(text, style: const TextStyle(fontFamily: 'monospace', fontSize: 11))),
          ),
          actions: [
            ...extra,
            TextButton(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: text));
                Navigator.pop(c);
                say('Copied.');
              },
              child: const Text('Copy'),
            ),
            TextButton(onPressed: () => Navigator.pop(c), child: const Text('Close')),
          ],
        ),
      );

  // Developer: asks the server a few questions and says how fast it answers.
  Future<void> serverCheck() async {
    final lines = <String>[];
    Future<void> hit(String label, String path, bool auth) async {
      final sw = Stopwatch()..start();
      try {
        final r = await http.get(Uri.parse('$apiBase$path'), headers: {if (auth && Api.token != null) 'Authorization': 'Bearer ${Api.token}'}).timeout(const Duration(seconds: 15));
        lines.add('${r.statusCode == 200 ? 'OK     ' : 'PROBLEM'} $label  ${r.statusCode}  ${sw.elapsedMilliseconds} ms');
      } catch (e) {
        lines.add('FAIL    $label  ${shortText(e, 80)}');
      }
    }

    say('Checking the server...');
    await hit('health', '/health', false);
    await hit('login (/me)', '/me', true);
    await hit('platforms', '/platforms', true);
    await hit('live stats', '/api/live/stats', true);
    await hit('flags', '/api/flags', true);
    lines.add('');
    lines.add('server: $apiBase');
    lines.add('app: $appVersion');
    if (!mounted) return;
    await showTextDialog('Server check', lines.join('\n'));
  }

  // Developer: shows the raw answer of a server route. Long keys and tokens are hidden.
  Future<void> apiExplorer() async {
    const paths = ['/me', '/platforms', '/streams', '/api/live/stats', '/api/flags', '/api/platforms/check'];
    final picked = await showDialog<String>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('Ask the server'),
        children: [
          for (final p in paths) SimpleDialogOption(onPressed: () => Navigator.pop(c, p), child: Text('GET $p')),
        ],
      ),
    );
    if (picked == null) return;
    String text;
    try {
      final r = await Api.call('GET', picked);
      text = const JsonEncoder.withIndent('  ').convert(r);
    } catch (e) {
      text = 'Error: $e';
    }
    if (!mounted) return;
    await showTextDialog('GET $picked', scrub(text));
  }

  // Developer: the app diary, newest first.
  Future<void> logViewer() async {
    final text = scrub(appLog.isEmpty ? '(empty)' : appLog.reversed.join('\n'));
    await showTextDialog(
      'App log (${appLog.length} lines)',
      text,
      extra: [
        TextButton(
          onPressed: () {
            appLog.clear();
            errorCounter = 0;
            Navigator.pop(context);
            say('Log cleared.');
          },
          child: const Text('Clear log'),
        ),
      ],
    );
  }

  // Developer: every stream remembered on this phone, as a table you can paste into a spreadsheet.
  Future<void> copyHistoryCsv() async {
    try {
      final raw = await AppPrefs.read('streamLog');
      if (raw == null || raw.isEmpty) {
        say('No streams recorded yet.');
        return;
      }
      final l = jsonDecode(raw) as List;
      final rows = <String>['started,seconds,data_mb,platforms,problems,peak_viewers'];
      for (final e in l) {
        final m = e as Map;
        rows.add('${m['at']},${m['secs']},${((m['mb'] as num?) ?? 0).toStringAsFixed(0)},${(m['platforms'] as List?)?.join('+') ?? ''},${m['errors'] ?? 0},${m['peak'] ?? 0}');
      }
      await Clipboard.setData(ClipboardData(text: rows.join('\n')));
      say('Copied ${rows.length - 1} streams as a table (CSV).');
    } catch (e) {
      say(shortText(e, 120));
    }
  }

  // Developer: can this phone and network reach the streaming servers? (OK = the port opens. It does not prove a key is right.)
  Future<void> portCheck() async {
    final targets = [
      ('YouTube', 'a.rtmp.youtube.com', 1935),
      ('Twitch', 'live.twitch.tv', 1935),
      ('Rumble', 'rtmp.rumble.com', 1935),
      ('Facebook', 'live-api-s.facebook.com', 443),
      ('Screamer server', 'unsx52uzj2q9.ample.run', 443),
    ];
    say('Testing connections (up to 6 seconds)...');
    final results = await Future.wait(targets.map((t) async {
      final sw = Stopwatch()..start();
      try {
        final sock = await Socket.connect(t.$2, t.$3, timeout: const Duration(seconds: 6));
        sock.destroy();
        return 'OK    ${t.$1}  ${t.$2}:${t.$3}  ${sw.elapsedMilliseconds} ms';
      } catch (e) {
        return 'FAIL  ${t.$1}  ${t.$2}:${t.$3}  ${shortText(e, 60)}';
      }
    }));
    final text = [
      ...results,
      '',
      'OK means this network lets the connection open.',
      'FAIL on a port-1935 line may mean your network blocks streaming.',
      'Kick is not tested here (its server address is not known to the app).',
    ].join('\n');
    if (!mounted) return;
    await showTextDialog('Can this network stream?', text);
  }

  // Developer: pretend there is a problem while live, to test alerts without breaking a real stream.
  Future<void> simulateProblem() async {
    final pick = await showDialog<String>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('Pretend there is a problem'),
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(24, 0, 24, 8),
            child: Text('Only works while you are live. It clears when the stream stops. Careful: the Restart stream button on the alert does a real restart.', style: TextStyle(fontSize: 12)),
          ),
          SimpleDialogOption(onPressed: () => Navigator.pop(c, 'ytdown'), child: const Text('YouTube is not receiving video')),
          SimpleDialogOption(onPressed: () => Navigator.pop(c, 'weak'), child: const Text('Weak connection')),
          SimpleDialogOption(onPressed: () => Navigator.pop(c, ''), child: const Text('Clear it')),
        ],
      ),
    );
    if (pick == null) return;
    simulate.value = pick;
    logEvent('Developer: simulate = ${pick.isEmpty ? 'off' : pick}');
    say(pick.isEmpty ? 'Cleared.' : 'Pretending: $pick. Go to Go Live while streaming.');
  }

  // Developer: every saved setting on this phone and the app state, in one list.
  Future<void> settingsViewer() async {
    const keys = ['theme', 'quality', 'sound', 'shape', 'local', 'last', 'ytTitle', 'ytPrivacy', 'countdown', 'confirmStop', 'vibrate', 'autoStop', 'dataCap', 'datedTitle', 'dev'];
    final lines = <String>[];
    for (final k in keys) {
      final v = await AppPrefs.read(k);
      lines.add('$k = ${v ?? '(not set)'}');
    }
    final nt = await AppPrefs.read('notes');
    lines.add('notes = ${nt == null ? '(not set)' : '${nt.length} characters'}');
    lines.add('');
    lines.add('--- app state ---');
    for (final e in debugState.entries) {
      lines.add('${e.key} = ${shortText(e.value, 200)}');
    }
    lines.add('push = ${pushStatus.value}');
    if (!mounted) return;
    await showTextDialog('Settings and state', scrub(lines.join('\n')));
  }

  // Developer: wipes the settings, saved setups, titles, notes and stream history kept on this phone. Login stays.
  Future<void> resetSettings() async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Reset this phone?'),
        content: const Text('Deletes saved settings, setups, titles, notes, quick replies and stream history on THIS phone. You stay signed in. Nothing on the server is touched.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Reset')),
        ],
      ),
    );
    if (sure != true) return;
    const keys = ['theme', 'quality', 'sound', 'shape', 'local', 'last', 'ytTitle', 'ytTitles', 'ytPrivacy', 'templates', 'streamLog', 'quickReplies', 'countdown', 'confirmStop', 'vibrate', 'autoStop', 'dataCap', 'datedTitle', 'notes', 'followersSeen', 'followersSeenAt', 'episode', 'checklistOn', 'checklist', 'liveSession'];
    for (final k in keys) {
      await AppPrefs.remove(k);
    }
    themeMode.value = ThemeMode.dark;
    logEvent('Developer: saved settings reset');
    if (mounted) setState(() {});
    say('Reset. Close Screamer completely and open it again.');
  }

  Widget planCard() {
    final scheme = Theme.of(context).colorScheme;
    final pro = tier == 'pro';
    final letter = email.isEmpty ? 'S' : email[0].toUpperCase();
    return SurfaceCard(
      margin: const EdgeInsets.fromLTRB(16, 4, 16, 12),
      padding: const EdgeInsets.all(16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          CircleAvatar(radius: 24, backgroundColor: scheme.primary.withAlpha(46), child: Text(letter, style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: scheme.primary))),
          const SizedBox(width: 14),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(email.isEmpty ? 'Signed in' : email, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 16)),
              const SizedBox(height: 4),
              Text(pro ? 'All platforms at once' : 'Free: 2 platforms at once', style: TextStyle(color: scheme.onSurfaceVariant)),
            ]),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(color: pro ? brandRed : scheme.outlineVariant, borderRadius: BorderRadius.circular(20)),
            child: Text(pro ? 'PRO' : 'FREE', style: TextStyle(color: pro ? Colors.white : scheme.onSurface, fontWeight: FontWeight.w800, fontSize: 12)),
          ),
        ]),
        if (!pro) ...[
          const SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            height: 46,
            child: FilledButton.icon(
              style: FilledButton.styleFrom(backgroundColor: brandRed, foregroundColor: Colors.white, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14))),
              onPressed: upgrade,
              icon: const Icon(Icons.star_rounded),
              label: Text(buying ? 'Opening...' : 'Upgrade to Pro'),
            ),
          ),
        ],
      ]),
    );
  }

  @override
  Widget build(BuildContext context) => ListView(padding: const EdgeInsets.only(bottom: 24), children: [
        if (error != null) Padding(padding: const EdgeInsets.all(16), child: Text(error!, style: const TextStyle(color: Colors.red))),
        planCard(),
        sectionLabel(context, 'Streaming'),
        settingsGroup(context, [
          ListTile(
                    leading: const Icon(Icons.high_quality),
                    title: const Text('Video quality'),
                    subtitle: Text(quality == 'low'
                        ? 'Data saver: about 0.4 GB per hour, per platform in Local mode'
                        : quality == 'high'
                            ? 'High: about 1.4 GB per hour, per platform in Local mode'
                            : 'Balanced: about 0.7 GB per hour, per platform in Local mode'),
                    trailing: DropdownButton<String>(
                      value: quality,
                      items: const [
                        DropdownMenuItem(value: 'low', child: Text('Data saver')),
                        DropdownMenuItem(value: 'balanced', child: Text('Balanced')),
                        DropdownMenuItem(value: 'high', child: Text('High')),
                      ],
                      onChanged: (v) async {
                        if (v == null) return;
                        await AppPrefs.write('quality', v);
                        if (mounted) setState(() => quality = v);
                      },
                    ),
                  ),
          ListTile(
                    leading: const Icon(Icons.graphic_eq),
                    title: const Text('Sound'),
                    subtitle: Text(sound == 'clear'
                        ? 'Clear voice (test): one channel, phone filters off. Close and reopen Screamer after changing.'
                        : 'Standard: stereo with phone filters. Close and reopen Screamer after changing.'),
                    trailing: DropdownButton<String>(
                      value: sound,
                      items: const [
                        DropdownMenuItem(value: 'standard', child: Text('Standard')),
                        DropdownMenuItem(value: 'clear', child: Text('Clear voice')),
                      ],
                      onChanged: (v) async {
                        if (v == null) return;
                        await AppPrefs.write('sound', v);
                        if (mounted) setState(() => sound = v);
                        say('Saved. Close Screamer completely and open it again.');
                      },
                    ),
                  ),
          ListTile(
                    leading: const Icon(Icons.brightness_6_outlined),
                    title: const Text('Appearance'),
                    trailing: ValueListenableBuilder<ThemeMode>(
                      valueListenable: themeMode,
                      builder: (context, mode, _) => DropdownButton<ThemeMode>(
                        value: mode,
                        items: const [
                          DropdownMenuItem(value: ThemeMode.system, child: Text('Phone setting')),
                          DropdownMenuItem(value: ThemeMode.light, child: Text('Light')),
                          DropdownMenuItem(value: ThemeMode.dark, child: Text('Dark')),
                        ],
                        onChanged: (v) async {
                          if (v == null) return;
                          themeMode.value = v;
                          await AppPrefs.write('theme', v == ThemeMode.light ? 'light' : (v == ThemeMode.dark ? 'dark' : 'system'));
                        },
                      ),
                    ),
                  ),
        ]),
        sectionLabel(context, 'Tools'),
        settingsGroup(context, [
          ListTile(
                    leading: const Icon(Icons.fact_check_outlined),
                    title: const Text('Check my connections'),
                    subtitle: const Text('Looks at the saved keys and says what is wrong'),
                    onTap: () async {
                      try {
                        final r = await Api.call('GET', '/api/platforms/check');
                        final checks = (r['checks'] as List?) ?? [];
                        if (!mounted) return;
                        await showDialog<void>(
                          context: context,
                          builder: (c) => AlertDialog(
                            title: const Text('My connections'),
                            content: SingleChildScrollView(
                              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                                if (checks.isEmpty) const Text('Nothing connected yet.'),
                                for (final k in checks)
                                  ListTile(
                                    dense: true,
                                    contentPadding: EdgeInsets.zero,
                                    leading: Icon(k['ok'] == true ? Icons.check_circle : Icons.error, color: k['ok'] == true ? Colors.green : Colors.red),
                                    title: Text('${k['platform']}'),
                                    subtitle: Text('${k['note']}'),
                                  ),
                                const SizedBox(height: 8),
                                Text('${r['note'] ?? ''}', style: Theme.of(context).textTheme.bodySmall),
                              ]),
                            ),
                            actions: [TextButton(onPressed: () => Navigator.pop(c), child: const Text('OK'))],
                          ),
                        );
                      } catch (e) {
                        say(shortText(friendly(e), 160));
                      }
                    },
                  ),
          ListTile(
                    leading: const Icon(Icons.history),
                    title: const Text('My past streams'),
                    onTap: showHistory,
                  ),
          ListTile(
                    leading: const Icon(Icons.notifications_none),
                    title: const Text('Notifications'),
                    subtitle: ValueListenableBuilder<List<String>>(valueListenable: inbox, builder: (context, v, _) => Text(v.isEmpty ? 'None yet (shows messages received while the app is open)' : '${v.length} message(s)')),
                    onTap: () => showDialog<void>(
                      context: context,
                      builder: (c) => AlertDialog(
                        title: const Text('Notifications'),
                        content: SizedBox(
                          width: double.maxFinite,
                          child: inbox.value.isEmpty ? const Text('Nothing yet.') : ListView(shrinkWrap: true, children: [for (final m in inbox.value) ListTile(dense: true, title: Text(m))]),
                        ),
                        actions: [TextButton(onPressed: () => Navigator.pop(c), child: const Text('Close'))],
                      ),
                    ),
                  ),
          ValueListenableBuilder<String>(
                    valueListenable: pushStatus,
                    builder: (context, value, _) => ListTile(
                      leading: const Icon(Icons.notifications_active_outlined),
                      title: const Text('Push messages'),
                      subtitle: SelectableText(value),
                    ),
                  ),
          ListTile(
                    leading: const Icon(Icons.send_outlined),
                    title: const Text('Send me a test push message'),
                    onTap: testPush,
                  ),
          ListTile(
                    leading: const Icon(Icons.bug_report_outlined),
                    title: const Text('Copy debug report'),
                    subtitle: const Text('Copies what the app did. Paste it to Claude. Contains no passwords or stream keys.'),
                    onTap: () async {
                      var recentLines = <String>['(none)'];
                      try {
                        final raw = await AppPrefs.read('streamLog');
                        if (raw != null && raw.isNotEmpty) {
                          final l = jsonDecode(raw) as List;
                          recentLines = l.skip(l.length > 5 ? l.length - 5 : 0).map((e) {
                            final m = e as Map;
                            return '${m['at']} ${m['secs']}s ${((m['mb'] as num?) ?? 0).toStringAsFixed(0)}MB ${(m['platforms'] as List?)?.join('+')} problems=${m['errors']}';
                          }).toList();
                        }
                      } catch (_) {}
                      final size = MediaQuery.of(context).size;
                      final report = [
                        'SCREAMER DEBUG REPORT',
                        'version: $appVersion',
                        'time: ${DateTime.now().toIso8601String()}',
                        'email: ${email.isEmpty ? '(unknown)' : email}',
                        'plan: $tier',
                        'quality: $quality',
                        'sound: $sound',
                        'screen: ${size.width.round()}x${size.height.round()}',
                        'problems counted: $errorCounter',
                        'developer tools: ${devMode.value}',
                        'push: ${pushStatus.value}',
                        for (final e in debugState.entries) '${e.key}: ${e.value}',
                        '--- last streams ---',
                        ...recentLines,
                        '--- log ---',
                        ...appLog,
                      ].map(scrub).join('\n');
                      await Clipboard.setData(ClipboardData(text: report));
                      say('Debug report copied. Paste it into Claude.');
                    },
                  ),
        ]),
        ValueListenableBuilder<bool>(
          valueListenable: devMode,
          builder: (context, on, _) => !on
              ? const SizedBox.shrink()
              : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  sectionLabel(context, 'Developer'),
                  settingsGroup(context, [
                    ListTile(leading: const Icon(Icons.monitor_heart_outlined), title: const Text('Server check'), subtitle: const Text('Is the server up, and how fast does it answer?'), onTap: serverCheck),
                    ListTile(leading: const Icon(Icons.data_object), title: const Text('Ask the server (API)'), subtitle: const Text('Shows the raw answer of a route'), onTap: apiExplorer),
                    ListTile(leading: const Icon(Icons.list_alt), title: const Text('App log'), subtitle: const Text('What the app did, newest first'), onTap: logViewer),
                    ListTile(leading: const Icon(Icons.table_chart_outlined), title: const Text('Copy stream history (CSV)'), subtitle: const Text('For a spreadsheet'), onTap: copyHistoryCsv),
                    ListTile(leading: const Icon(Icons.network_check), title: const Text('Can this network stream?'), subtitle: const Text('Tests the streaming servers from this phone'), onTap: portCheck),
                    ListTile(leading: const Icon(Icons.science_outlined), title: const Text('Pretend there is a problem'), subtitle: const Text('Test the alerts while live'), onTap: simulateProblem),
                    ListTile(leading: const Icon(Icons.tune), title: const Text('Settings and state'), subtitle: const Text('Everything saved on this phone'), onTap: settingsViewer),
                    ListTile(leading: const Icon(Icons.restart_alt), title: const Text('Reset saved settings'), subtitle: const Text('Start fresh on this phone'), onTap: resetSettings),
                    ListTile(
                      leading: const Icon(Icons.developer_mode),
                      title: const Text('Turn developer tools off'),
                      onTap: () async {
                        devMode.value = false;
                        await AppPrefs.write('dev', '0');
                      },
                    ),
                  ]),
                ]),
        ),
        sectionLabel(context, 'Help'),
        settingsGroup(context, [
          ListTile(
                    leading: const Icon(Icons.help_outline),
                    title: const Text('Help'),
                    subtitle: const Text('Common problems and what to do'),
                    onTap: () => showDialog<void>(
                      context: context,
                      builder: (c) => AlertDialog(
                        title: const Text('Help'),
                        content: const SingleChildScrollView(
                          child: Text(
                            'Video stops when I leave the app: keep Screamer open on the screen while live. We are still fixing this.\n\n'
                            'YouTube does not go live: open YouTube Studio > Go live once before you start, so a broadcast is waiting.\n\n'
                            'A platform says invalid key: open Platforms and save a fresh stream key.\n\n'
                            'Using a lot of data: choose Data saver in Account. Local mode uploads once per platform.\n\n'
                            'Still stuck: tap Copy debug report and send it to Claude.',
                          ),
                        ),
                        actions: [TextButton(onPressed: () => Navigator.pop(c), child: const Text('OK'))],
                      ),
                    ),
                  ),
          ListTile(
                    leading: const Icon(Icons.compare_arrows),
                    title: const Text('Free or Pro?'),
                    subtitle: Text(tier == 'pro' ? 'You are on Pro' : 'Compare what you get'),
                    onTap: () => showDialog<void>(
                      context: context,
                      builder: (c) => AlertDialog(
                        title: const Text('Free or Pro'),
                        content: const SingleChildScrollView(
                          child: Text(
                            'FREE\n- Stream to 2 platforms at once\n- Every other feature\n\n'
                            'PRO (UGX 25,000 per month)\n- Stream to all your platforms at once\n- Everything in Free\n\n'
                            'Pro is bought through Google Play once the Play Store version is live.',
                          ),
                        ),
                        actions: [
                          if (tier != 'pro') TextButton(onPressed: () { Navigator.pop(c); upgrade(); }, child: const Text('Upgrade')),
                          TextButton(onPressed: () => Navigator.pop(c), child: const Text('Close')),
                        ],
                      ),
                    ),
                  ),
          ListTile(leading: const Icon(Icons.privacy_tip_outlined), title: const Text('Privacy policy'), onTap: () => open('/privacy')),
          ListTile(leading: const Icon(Icons.description_outlined), title: const Text('Terms of use'), onTap: () => open('/terms')),
        ]),
        sectionLabel(context, 'Account'),
        settingsGroup(context, [
          ListTile(leading: const Icon(Icons.download_outlined), title: const Text('See my data'), onTap: export),
          ListTile(leading: const Icon(Icons.logout), title: const Text('Sign out'), onTap: widget.onSignOut),
          ListTile(
                      leading: const Icon(Icons.delete_forever, color: Colors.red),
                      title: const Text('Delete account', style: TextStyle(color: Colors.red)),
                      onTap: deleteAccount),
        ]),
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () async {
              devTaps++;
              if (devTaps >= 7) {
                devTaps = 0;
                final on = !devMode.value;
                devMode.value = on;
                await AppPrefs.write('dev', on ? '1' : '0');
                say(on ? 'Developer tools are ON (see Account).' : 'Developer tools are OFF.');
              }
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Center(child: Text('Screamer $appVersion', style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant))),
            ),
          ),
        ),
      ]);
}


// ---------- small helpers ----------

// "1 hour 18 minutes" instead of 1.3 hours
String fmtHM(num secs) {
  final mins = (secs / 60).round();
  final h = mins ~/ 60;
  final m = mins % 60;
  if (h == 0) return '$m ${m == 1 ? 'minute' : 'minutes'}';
  final hp = '$h ${h == 1 ? 'hour' : 'hours'}';
  if (m == 0) return hp;
  return '$hp $m ${m == 1 ? 'minute' : 'minutes'}';
}

String fmtHMShort(num secs) {
  final mins = (secs / 60).round();
  final h = mins ~/ 60;
  final m = mins % 60;
  if (h == 0) return '${m}m';
  return '${h}h ${m}m';
}

String fmtDuration(int total) {
  final h = total ~/ 3600;
  final m = (total % 3600) ~/ 60;
  final sec = total % 60;
  final mm = m.toString().padLeft(2, '0');
  final ss = sec.toString().padLeft(2, '0');
  return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
}

String fmtNum(dynamic v) {
  final num n = v is num ? v : (num.tryParse('$v') ?? 0);
  if (n >= 1000000) return '${(n / 1000000).toStringAsFixed(1)}M';
  if (n >= 1000) return '${(n / 1000).toStringAsFixed(1)}K';
  return n.toInt().toString();
}

String fmtWhen(DateTime d) {
  const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  final h = d.hour.toString().padLeft(2, '0');
  final m = d.minute.toString().padLeft(2, '0');
  return '${days[d.weekday - 1]} ${d.day} ${months[d.month - 1]}, $h:$m';
}

// Small settings kept on this phone.
class AppPrefs {
  static const _s = FlutterSecureStorage();

  static Future<String?> read(String key) async {
    try {
      return await _s.read(key: 'pref_$key');
    } catch (_) {
      return null;
    }
  }

  static Future<void> write(String key, String value) async {
    try {
      await _s.write(key: 'pref_$key', value: value);
    } catch (_) {}
  }

  static Future<void> remove(String key) async {
    try {
      await _s.delete(key: 'pref_$key');
    } catch (_) {}
  }

  // Sound modes. 'standard' is what v15 used (stereo, phone noise filters ON).
  // 'clear' is a test: one microphone channel, phone noise/echo filters OFF. Which one removes the crackle is unproven.
  static Future<AudioConfig> audioConfig() async {
    final m = await read('sound');
    if (m == 'clear') {
      return AudioConfig(bitrate: 128000, channel: Channel.mono, sampleRate: SampleRate.kHz_44_1, enableEchoCanceler: false, enableNoiseSuppressor: false);
    }
    return AudioConfig();
  }

  static Future<VideoConfig> videoConfig() async {
    final q = await read('quality');
    if (q == 'low') return VideoConfig(bitrate: 800000, resolution: Resolution.RESOLUTION_480, fps: 24);
    if (q == 'high') return VideoConfig(bitrate: 3000000, resolution: Resolution.RESOLUTION_1080, fps: 30);
    return VideoConfig(bitrate: 1500000, resolution: Resolution.RESOLUTION_720, fps: 30);
  }
}

// A platform button: tap to pick it for the stream.
class PlatformTile extends StatelessWidget {
  final String name;
  final bool selected;
  final bool enabled;
  final double? width;
  final VoidCallback onTap;
  const PlatformTile({super.key, required this.name, required this.selected, required this.enabled, required this.onTap, this.width});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Opacity(
      opacity: enabled || selected ? 1 : 0.5,
      child: Material(
        color: selected ? scheme.primary.withAlpha(36) : scheme.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: selected ? scheme.primary : scheme.outlineVariant, width: selected ? 1.6 : 1),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: enabled ? onTap : null,
          child: SizedBox(
            width: width ?? 104,
            height: 58,
            child: Center(
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                PlatformLogo(name: name, size: 24),
                const SizedBox(width: 8),
                Flexible(child: Text(capFirst(name), maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w700))),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

// ---------- v34: Screamer design system components ----------

const Color screamerGood = Color(0xFF32D296);
const Color screamerWarn = Color(0xFFF5BB55);

class ScreamerCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry margin;
  const ScreamerCard({super.key, required this.child, this.padding = const EdgeInsets.all(16), this.margin = const EdgeInsets.fromLTRB(16, 0, 16, 12)});
  @override
  Widget build(BuildContext context) => SurfaceCard(margin: margin, padding: padding, child: child);
}

class ScreamerButton extends StatelessWidget {
  final String label;
  final IconData? icon;
  final VoidCallback? onPressed;
  final bool quiet;
  const ScreamerButton({super.key, required this.label, this.icon, this.onPressed, this.quiet = false});
  @override
  Widget build(BuildContext context) {
    final text = Text(label);
    if (quiet) return icon == null ? OutlinedButton(onPressed: onPressed, child: text) : OutlinedButton.icon(onPressed: onPressed, icon: Icon(icon, size: 18), label: text);
    return icon == null ? FilledButton(onPressed: onPressed, child: text) : FilledButton.icon(onPressed: onPressed, icon: Icon(icon, size: 18), label: text);
  }
}

class ScreamerIconButton extends StatelessWidget {
  final IconData icon;
  final String tip;
  final VoidCallback? onPressed;
  const ScreamerIconButton({super.key, required this.icon, required this.tip, this.onPressed});
  @override
  Widget build(BuildContext context) => IconButton.filledTonal(tooltip: tip, onPressed: onPressed, icon: Icon(icon));
}

class SectionHeader extends StatelessWidget {
  final String title;
  final String? trailing;
  const SectionHeader(this.title, {super.key, this.trailing});
  @override
  Widget build(BuildContext context) {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
      child: Row(children: [
        Expanded(child: Text(title, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800))),
        if (trailing != null) Text(trailing!, style: TextStyle(fontSize: 13, color: muted)),
      ]),
    );
  }
}

class StatusIndicator extends StatelessWidget {
  final String label;
  final Color color;
  const StatusIndicator({super.key, required this.label, required this.color});
  @override
  Widget build(BuildContext context) => Row(mainAxisSize: MainAxisSize.min, children: [
        AnimatedContainer(duration: const Duration(milliseconds: 300), width: 8, height: 8, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
        const SizedBox(width: 6),
        Flexible(child: Text(label, style: TextStyle(fontSize: 13, color: color, fontWeight: FontWeight.w600))),
      ]);
}

class StatisticDisplay extends StatelessWidget {
  final String value;
  final String label;
  const StatisticDisplay({super.key, required this.value, required this.label});
  @override
  Widget build(BuildContext context) => Column(children: [
        Text(value, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800)),
        const SizedBox(height: 2),
        Text(label, style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
      ]);
}

class EmptyState extends StatelessWidget {
  final IconData icon;
  final String title;
  final String text;
  const EmptyState({super.key, required this.icon, required this.title, required this.text});
  @override
  Widget build(BuildContext context) {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 20),
      child: Column(children: [
        Icon(icon, size: 36, color: muted),
        const SizedBox(height: 10),
        Text(title, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 16)),
        const SizedBox(height: 4),
        Text(text, textAlign: TextAlign.center, style: TextStyle(color: muted)),
      ]),
    );
  }
}

class LoadingState extends StatelessWidget {
  const LoadingState({super.key});
  @override
  Widget build(BuildContext context) => const Padding(padding: EdgeInsets.all(32), child: Center(child: CircularProgressIndicator(strokeWidth: 3)));
}

Future<bool> confirmDialog(BuildContext context, {required String title, required String text, String ok = 'Yes'}) async {
  final r = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text(title),
      content: Text(text),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(ok)),
      ],
    ),
  );
  return r == true;
}

Future<T?> showScreamerSheet<T>(BuildContext context, Widget child) => showModalBottomSheet<T>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (c) => SafeArea(child: Padding(padding: const EdgeInsets.fromLTRB(20, 0, 20, 16), child: SingleChildScrollView(child: child))),
    );

class PlatformCard extends StatelessWidget {
  final String name;
  final String status;
  final Color color;
  final bool connected;
  final VoidCallback onTap;
  final String? note;
  const PlatformCard({super.key, required this.name, required this.status, required this.color, required this.connected, required this.onTap, this.note});
  @override
  Widget build(BuildContext context) => ScreamerCard(
        padding: EdgeInsets.zero,
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 10),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(children: [
              PlatformLogo(name: name, size: 44),
              const SizedBox(width: 14),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(capFirst(name), style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 4),
                  StatusIndicator(label: status, color: color),
                  if (note != null) ...[
                    const SizedBox(height: 4),
                    Text(note!, style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
                  ],
                ]),
              ),
              const SizedBox(width: 8),
              connected
                  ? OutlinedButton(style: OutlinedButton.styleFrom(minimumSize: const Size(0, 40)), onPressed: onTap, child: const Text('Manage'))
                  : FilledButton(style: FilledButton.styleFrom(minimumSize: const Size(0, 40)), onPressed: onTap, child: const Text('Connect')),
            ]),
          ),
        ),
      );
}

// The bottom bar: Go Live sits in the middle and stands out.
class ScreamerNavigation extends StatelessWidget {
  final int index;
  final ValueChanged<int> onTap;
  const ScreamerNavigation({super.key, required this.index, required this.onTap});
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final muted = scheme.onSurfaceVariant;
    Widget item(int i, IconData icon, IconData selIcon, String label) {
      final sel = index == i;
      return Expanded(
        child: InkWell(
          onTap: () => onTap(i),
          child: SizedBox(
            height: 68,
            child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
              AnimatedContainer(
                duration: const Duration(milliseconds: 220),
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                decoration: BoxDecoration(color: sel ? brandPurple.withAlpha(56) : Colors.transparent, borderRadius: BorderRadius.circular(16)),
                child: Icon(sel ? selIcon : icon, size: 24, color: sel ? const Color(0xFFA78BFA) : muted),
              ),
              const SizedBox(height: 2),
              Text(label, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: sel ? scheme.onSurface : muted)),
            ]),
          ),
        ),
      );
    }

    final goSel = index == 2;
    return Container(
      decoration: BoxDecoration(color: scheme.surface, border: Border(top: BorderSide(color: scheme.outlineVariant))),
      child: SafeArea(
        top: false,
        child: Row(children: [
          item(0, Icons.home_outlined, Icons.home, 'Home'),
          item(1, Icons.tune, Icons.tune, 'Studio'),
          Expanded(
            child: InkWell(
              onTap: () => onTap(2),
              child: SizedBox(
                height: 68,
                child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                  AnimatedContainer(
                    duration: const Duration(milliseconds: 220),
                    width: 46,
                    height: 46,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [Color(0xFFA78BFA), Color(0xFF6D4BC3)]),
                      boxShadow: [BoxShadow(color: brandPurple.withAlpha(goSel ? 140 : 80), blurRadius: goSel ? 16 : 10, spreadRadius: goSel ? 1 : 0)],
                    ),
                    child: const Icon(Icons.videocam, color: Colors.white, size: 24),
                  ),
                  const SizedBox(height: 3),
                  Text('Go Live', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: goSel ? scheme.onSurface : muted)),
                ]),
              ),
            ),
          ),
          item(3, Icons.insights_outlined, Icons.insights, 'Insights'),
          item(4, Icons.person_outline, Icons.person, 'Profile'),
        ]),
      ),
    );
  }
}

// ---------- Home: the creator's command centre ----------

class HomeTab extends StatefulWidget {
  final bool active;
  final ValueChanged<int> onGo;
  const HomeTab({super.key, required this.active, required this.onGo});
  @override
  State<HomeTab> createState() => _HomeTabState();
}

class _HomeTabState extends State<HomeTab> {
  List<String> ready = [];
  List<Map<String, dynamic>> log = [];
  bool loading = true;
  String? error;

  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  void didUpdateWidget(HomeTab old) {
    super.didUpdateWidget(old);
    if (widget.active && !old.active) load();
  }

  Future<void> load() async {
    List<String> list = ready;
    String? err;
    try {
      final r = await Api.call('GET', '/platforms');
      final raw = (r['platforms'] as List?) ?? [];
      list = raw.where((p) => !(p is Map && p['hasStreamKey'] == false)).map((p) => p is Map ? p['platform'].toString() : p.toString()).toList();
    } catch (e) {
      err = shortText(friendly(e), 140);
    }
    var l = <Map<String, dynamic>>[];
    try {
      final s = await AppPrefs.read('streamLog');
      if (s != null && s.isNotEmpty) {
        l = (jsonDecode(s) as List).map((e) => Map<String, dynamic>.from(e as Map)).toList();
      }
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      ready = list;
      log = l;
      loading = false;
      error = err;
    });
  }

  Widget quick(IconData icon, String label, VoidCallback onTap) => Expanded(
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(children: [
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(color: brandPurple.withAlpha(40), borderRadius: BorderRadius.circular(16)),
                child: Icon(icon, color: const Color(0xFFA78BFA)),
              ),
              const SizedBox(height: 6),
              Text(label, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
            ]),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final h = DateTime.now().hour;
    final greet = h < 12 ? 'Good morning' : (h < 17 ? 'Good afternoon' : 'Good evening');
    final recent = log.reversed.take(3).toList();
    return RefreshIndicator(
      onRefresh: load,
      child: ListView(physics: const AlwaysScrollableScrollPhysics(), padding: const EdgeInsets.only(bottom: 24), children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(greet, style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w800)),
            const SizedBox(height: 2),
            Text(ready.isEmpty ? 'Let us get you set up.' : 'Ready when you are.', style: TextStyle(color: muted, fontSize: 15)),
          ]),
        ),
        if (loading)
          const LoadingState()
        else ...[
          if (error != null)
            Padding(padding: const EdgeInsets.fromLTRB(20, 0, 20, 12), child: Text('Could not check your platforms: $error', style: const TextStyle(color: Color(0xFFF16B78)))),
          ScreamerCard(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              StatusIndicator(
                label: ready.isEmpty ? 'Setup needed' : 'Ready to go live',
                color: ready.isEmpty ? screamerWarn : screamerGood,
              ),
              const SizedBox(height: 10),
              Text(
                ready.isEmpty ? 'No platform is ready yet' : '${ready.length} ${ready.length == 1 ? 'platform' : 'platforms'} ready',
                style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 4),
              Text(ready.isEmpty ? 'Connect at least one platform to start streaming.' : 'Your next stream will go to all the platforms you select.', style: TextStyle(color: muted)),
              if (ready.isNotEmpty) ...[
                const SizedBox(height: 12),
                Wrap(spacing: 8, runSpacing: 8, children: [for (final n in ready) PlatformLogo(name: n, size: 32)]),
              ],
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                child: ScreamerButton(
                  label: ready.isEmpty ? 'Connect a platform' : 'Go Live',
                  icon: ready.isEmpty ? Icons.link : Icons.videocam,
                  onPressed: () => widget.onGo(ready.isEmpty ? 1 : 2),
                ),
              ),
            ]),
          ),
          const SectionHeader('Quick actions'),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(children: [
              quick(Icons.videocam, 'Go Live', () => widget.onGo(2)),
              quick(Icons.link, 'Platforms', () {
                studioTabRequest.value = 0;
                widget.onGo(1);
              }),
              quick(Icons.event, 'Schedule', () {
                studioTabRequest.value = 2;
                widget.onGo(1);
              }),
              quick(Icons.settings_outlined, 'Settings', () => widget.onGo(4)),
            ]),
          ),
          const SectionHeader('Recent activity'),
          if (recent.isEmpty)
            const EmptyState(icon: Icons.history, title: 'No streams yet', text: 'Your first stream will show up here.')
          else
            ScreamerCard(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              child: Column(children: [
                for (var i = 0; i < recent.length; i++) ...[
                  if (i > 0) Divider(height: 1, color: Theme.of(context).colorScheme.outlineVariant),
                  Builder(builder: (context) {
                    final r = recent[i];
                    final at = DateTime.tryParse('${r['at']}');
                    final plats = ((r['platforms'] as List?) ?? []).map((e) => '$e').toList();
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Row(children: [
                        Expanded(
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Text(at == null ? '-' : fmtWhen(at.toLocal()), style: const TextStyle(fontWeight: FontWeight.w700)),
                            const SizedBox(height: 2),
                            Text('${fmtHM((r['secs'] as num?) ?? 0)}  |  ${plats.isEmpty ? '-' : plats.join(', ')}', style: TextStyle(fontSize: 13, color: muted)),
                          ]),
                        ),
                      ]),
                    );
                  }),
                ],
              ]),
            ),
          const SectionHeader('Performance'),
          if (log.isEmpty)
            const EmptyState(icon: Icons.insights, title: 'No numbers yet', text: 'Streaming time, data and streaks appear after your first stream.')
          else ...[
            Padding(padding: const EdgeInsets.symmetric(horizontal: 16), child: myNumbersCard(context, log)),
          ],
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: ScreamerButton(
              label: 'Full insights',
              icon: Icons.bar_chart,
              quiet: true,
              onPressed: () => widget.onGo(3),
            ),
          ),
        ],
      ]),
    );
  }
}

// ---------- Studio: platforms, titles and schedule ----------

class StudioScreen extends StatefulWidget {
  const StudioScreen({super.key});
  @override
  State<StudioScreen> createState() => _StudioScreenState();
}

class _StudioScreenState extends State<StudioScreen> with SingleTickerProviderStateMixin {
  late final TabController tc;

  void onRequest() {
    final i = studioTabRequest.value;
    if (i >= 0 && i < 3 && tc.index != i) tc.animateTo(i);
  }

  @override
  void initState() {
    super.initState();
    tc = TabController(length: 3, vsync: this, initialIndex: studioTabRequest.value.clamp(0, 2));
    studioTabRequest.addListener(onRequest);
  }

  @override
  void dispose() {
    studioTabRequest.removeListener(onRequest);
    tc.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(children: [
        TabBar(controller: tc, tabs: const [Tab(text: 'Platforms'), Tab(text: 'Captions'), Tab(text: 'Schedule')]),
        Expanded(child: TabBarView(controller: tc, children: const [PlatformsScreen(), CaptionsTab(), ScheduleTab()])),
      ]);
}

// ---------- Community: all chats in one place ----------

class CommunityScreen extends StatelessWidget {
  final bool active;
  const CommunityScreen({super.key, required this.active});
  @override
  Widget build(BuildContext context) {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return Column(children: [
      ScreamerCard(
        margin: const EdgeInsets.fromLTRB(16, 4, 16, 8),
        padding: const EdgeInsets.all(12),
        child: Row(children: [
          const Icon(Icons.bolt, color: Color(0xFFA78BFA)),
          const SizedBox(width: 10),
          Expanded(child: Text('Polls, questions, giveaways and the spam shield run while you are live. Open Go Live, then tap More.', style: TextStyle(fontSize: 13, color: muted))),
        ]),
      ),
      Expanded(child: ChatScreen(active: active)),
    ]);
  }
}

// ---------- Insights: analytics and chat ----------

class InsightsScreen extends StatefulWidget {
  final bool active;
  const InsightsScreen({super.key, required this.active});
  @override
  State<InsightsScreen> createState() => _InsightsScreenState();
}

class _InsightsScreenState extends State<InsightsScreen> with SingleTickerProviderStateMixin {
  late final TabController tc;

  @override
  void initState() {
    super.initState();
    tc = TabController(length: 2, vsync: this);
    tc.addListener(() {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    tc.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(children: [
        TabBar(controller: tc, tabs: const [Tab(text: 'Analytics'), Tab(text: 'Chat')]),
        Expanded(
          child: TabBarView(
            controller: tc,
            children: [
              AnalyticsScreen(active: widget.active && tc.index == 0),
              ChatScreen(active: widget.active && tc.index == 1),
            ],
          ),
        ),
      ]);
}

// Opens a trending or recent item in the platform's own app or site. Only these sites are allowed.
Future<void> openTrendLink(BuildContext context, String url) async {
  final u = Uri.tryParse(url);
  const ok = {'youtube.com', 'www.youtube.com', 'm.youtube.com', 'twitch.tv', 'www.twitch.tv', 'kick.com', 'www.kick.com'};
  if (u == null || u.scheme != 'https' || !ok.contains(u.host)) return;
  try {
    final opened = await launchUrl(u, mode: LaunchMode.externalApplication);
    if (!opened && context.mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not open the link.')));
  } catch (_) {
    if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not open the link.')));
  }
}

class AnalyticsScreen extends StatefulWidget {
  final bool active;
  const AnalyticsScreen({super.key, required this.active});
  @override
  State<AnalyticsScreen> createState() => _AnalyticsScreenState();
}

class _AnalyticsScreenState extends State<AnalyticsScreen> {
  String trendPick = '';
  Map<String, dynamic>? data;
  Map<String, dynamic> live = {};
  String? error;
  Timer? timer;

  @override
  void initState() {
    super.initState();
    if (widget.active) start();
  }

  @override
  void didUpdateWidget(AnalyticsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) start();
    if (!widget.active && oldWidget.active) timer?.cancel();
  }

  void start() {
    load();
    timer?.cancel();
  }

  Map<String, dynamic>? niche;
  bool nicheBusy = false;
  String nichePick = 'youtube';

  Future<void> loadNiche() async {
    if (nicheBusy) return;
    if (mounted) setState(() => nicheBusy = true);
    try {
      final r = await Api.call('GET', '/api/niche/trending');
      if (mounted) setState(() => niche = r);
    } catch (_) {
    } finally {
      if (mounted) setState(() => nicheBusy = false);
    }
  }

  Future<void> editNiche() async {
    Map<String, dynamic> o = {};
    try {
      o = await Api.call('GET', '/api/niche');
    } catch (_) {}
    if (!mounted) return;
    final saved = await Navigator.of(context).push<bool>(MaterialPageRoute(builder: (_) => NicheProfileScreen(overview: o)));
    if (saved == true) loadNiche();
  }

  Widget nicheTile(dynamic it, int rank) => trendTile(it, rank);

  List<Widget> nicheSection(BuildContext context) {
    final n = niche;
    final profile = (n?['profile'] as Map?) ?? {};
    final kws = (profile['keywords'] as List?) ?? [];
    final head = Row(children: [
      Expanded(child: Text('In your niche', style: Theme.of(context).textTheme.titleMedium)),
      TextButton.icon(onPressed: editNiche, icon: const Icon(Icons.tune, size: 18), label: Text(kws.isEmpty ? 'Set up' : 'Edit')),
    ]);
    if (n == null) {
      return <Widget>[const SizedBox(height: 8), head, if (nicheBusy) const LinearProgressIndicator()];
    }
    if (kws.isEmpty) {
      return <Widget>[
        const SizedBox(height: 8),
        head,
        GlowCard(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Tell Screamer what you make', style: TextStyle(fontWeight: FontWeight.w800, color: Colors.white, fontSize: 16)),
            const SizedBox(height: 6),
            const Text('Your niche, your style, who you make it for, and a few keywords. Then you see what is trending in exactly that, on every platform.', style: TextStyle(color: Color(0xFFAAAABB), fontSize: 13)),
            const SizedBox(height: 10),
            FilledButton(onPressed: editNiche, child: const Text('Set up my niche')),
          ]),
        ),
      ];
    }
    final tabs = <String, List>{};
    for (final k in ['youtube', 'twitch', 'kick']) {
      final m = n[k];
      if (m is Map) tabs[k] = (m['items'] as List?) ?? [];
    }
    final admired = (n['admired'] as List?) ?? [];
    if (admired.isNotEmpty) tabs['admired'] = [];
    final names = tabs.keys.toList();
    final pick = names.contains(nichePick) ? nichePick : (names.isEmpty ? '' : names.first);
    final summary = [
      if ('${profile['niche'] ?? ''}'.isNotEmpty) '${profile['niche']}',
      if ('${profile['audience'] ?? ''}'.isNotEmpty) 'for ${profile['audience']}',
    ].join(' ');
    final out = <Widget>[
      const SizedBox(height: 8),
      head,
      if (summary.isNotEmpty) Text(summary, style: const TextStyle(color: Color(0xFFAAAABB), fontSize: 12)),
      Text('Keywords: ${kws.join(', ')}', style: const TextStyle(color: Color(0xFF8E8AA3), fontSize: 12)),
      if (names.isNotEmpty)
        Wrap(spacing: 8, children: [
          for (final k in names) ChoiceChip(label: Text(k == 'admired' ? 'Creators you like' : capFirst(k)), selected: k == pick, onSelected: (_) => setState(() => nichePick = k)),
        ]),
    ];
    if (pick == 'admired') {
      for (final a in admired) {
        final m = a as Map;
        out.add(Padding(padding: const EdgeInsets.only(top: 8), child: Text('${m['name']}', style: const TextStyle(fontWeight: FontWeight.w800, color: Colors.white))));
        final items = (m['items'] as List?) ?? [];
        if (items.isEmpty) out.add(Text('${m['note'] ?? 'Nothing to show.'}', style: const TextStyle(color: Color(0xFF8E8AA3), fontSize: 12)));
        for (var i = 0; i < items.length; i++) {
          out.add(nicheTile(items[i], i + 1));
        }
      }
    } else if (pick.isNotEmpty) {
      final m = n[pick] as Map;
      final items = (m['items'] as List?) ?? [];
      final note = '${m['note'] ?? ''}';
      if (note.isNotEmpty) out.add(Padding(padding: const EdgeInsets.only(top: 6), child: Text(note, style: const TextStyle(color: Color(0xFF8E8AA3), fontSize: 12))));
      for (var i = 0; i < items.length; i++) {
        out.add(nicheTile(items[i], i + 1));
      }
      if (pick == 'youtube' && m['stale'] == true) out.add(const Text('Showing the last saved list.', style: TextStyle(color: Color(0xFF8E8AA3), fontSize: 12)));
    } else {
      out.add(const Padding(padding: EdgeInsets.only(top: 6), child: Text('Connect YouTube, Twitch or Kick to see your niche here.', style: TextStyle(color: Color(0xFF8E8AA3), fontSize: 12))));
    }
    final left = n['youtubeSearchesLeft'];
    if (left is num) out.add(Padding(padding: const EdgeInsets.only(top: 6), child: Text('YouTube searches left today: ${left.toInt()} (refreshed every 6 hours to stay within the daily limit).', style: const TextStyle(color: Color(0xFF8E8AA3), fontSize: 11))));
    return out;
  }

  String? growthNote;
  Map<String, (int, int)> perPlatform = {};
  List<Map<String, dynamic>> streamLog = [];

  Future<void> loadStreamLog() async {
    try {
      final raw = await AppPrefs.read('streamLog');
      if (raw == null || raw.isEmpty) return;
      final list = (jsonDecode(raw) as List).map((e) => Map<String, dynamic>.from(e as Map)).toList();
      if (mounted) setState(() => streamLog = list);
    } catch (_) {}
  }

  // Followers over time. The server keeps no history, so the phone remembers the last number it saw.
  Future<void> trackGrowth(num followers) async {
    try {
      final now = followers.toInt();
      final prevRaw = await AppPrefs.read('followersSeen');
      final prevAt = await AppPrefs.read('followersSeenAt');
      if (prevRaw != null && prevAt != null) {
        final diff = now - (int.tryParse(prevRaw) ?? now);
        final when = DateTime.tryParse(prevAt);
        final since = when == null ? '' : ' since ${fmtWhen(when.toLocal())}';
        growthNote = diff == 0 ? 'Followers unchanged$since.' : 'Followers ${diff > 0 ? '+' : ''}$diff$since.';
      } else {
        growthNote = 'Growth shows from your next visit. This phone starts remembering your follower count now.';
      }
      await AppPrefs.write('followersSeen', '$now');
      await AppPrefs.write('followersSeenAt', DateTime.now().toIso8601String());
    } catch (_) {}
  }

  Future<void> loadPerPlatform() async {
    try {
      final r = await Api.call('GET', '/streams');
      final m = <String, (int, int)>{};
      for (final s in (r['streams'] as List?) ?? []) {
        final secs = ((s['durationSeconds'] as num?) ?? 0).toInt();
        for (final p in (s['platforms'] as List?) ?? []) {
          final old = m['$p'] ?? (0, 0);
          m['$p'] = (old.$1 + 1, old.$2 + secs);
        }
      }
      if (mounted) setState(() => perPlatform = m);
    } catch (_) {}
  }

  Future<void> load() async {
    loadStreamLog();
    try {
      final r = await Api.call('GET', '/api/analytics');
      loadPerPlatform();
      loadNiche();
      final f = (r['totals'] as Map?)?['followers'];
      if (f is num) await trackGrowth(f);
      if (mounted) {
        setState(() {
          data = r;
          error = null;
        });
      }
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    }
  }

  Future<void> pollLive() async {
    try {
      final r = await Api.call('GET', '/api/live/stats');
      if (mounted) setState(() => live = r);
    } catch (_) {}
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  Widget box(String label, String value) => Expanded(
        child: Padding(
          padding: const EdgeInsets.all(4),
          child: GlowCard(
            padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 8),
            child: Column(children: [
              Text(value, style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w800, color: Colors.white)),
              const SizedBox(height: 4),
              Text(label, textAlign: TextAlign.center, style: const TextStyle(fontSize: 11, color: Color(0xFFAAAABB))),
            ]),
          ),
        ),
      );

  // One card per connected platform: its own numbers, and a plain note when the platform does not share something.
  Widget statChip(String text) => Container(
        margin: const EdgeInsets.only(right: 6, top: 6),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(color: const Color(0x22FFFFFF), borderRadius: BorderRadius.circular(20)),
        child: Text(text, style: const TextStyle(fontSize: 12, color: Colors.white70)),
      );

  Widget platformStatsCard(Map p) {
    final name = '${p['name']}';
    final followers = p['followers'];
    final subs = ((p['subscribers'] as num?) ?? 0);
    final views = ((p['views'] as num?) ?? 0);
    final videos = ((p['videos'] as num?) ?? 0);
    final limits = '${p['limits'] ?? ''}';
    final channelName = '${p['channel'] ?? ''}';
    final big = followers != null ? fmtNum(followers) : (subs > 0 ? fmtNum(subs) : '-');
    final bigLabel = followers != null ? 'followers' : (subs > 0 ? 'subscribers' : 'followers not shared');
    return Padding(
      padding: const EdgeInsets.all(4),
      child: GlowCard(
        glow: platformColor(name),
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            PlatformLogo(name: name, size: 46),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(capFirst(name), style: const TextStyle(fontWeight: FontWeight.w800, color: Colors.white, fontSize: 18)),
                if (channelName.isNotEmpty) Text(channelName, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13, color: Color(0xFFAAAABB))),
              ]),
            ),
            Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
              Text(big, style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w900, color: Colors.white)),
              Text(bigLabel, style: const TextStyle(fontSize: 11, color: Color(0xFFAAAABB))),
            ]),
          ]),
          Wrap(children: [
            if (followers != null && subs > 0) statChip('${fmtNum(subs)} subscribers'),
            if (views > 0) statChip('${fmtNum(views)} views'),
            if (videos > 0) statChip('${fmtNum(videos)} videos'),
          ]),
          if (limits.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 8), child: Text(limits, style: const TextStyle(fontSize: 11, color: Color(0xFF8E8AA3)))),
        ]),
      ),
    );
  }

  Widget trendTile(dynamic it, int rank) {
    final title = '${it['title']}';
    final channel = '${it['channel']}';
    final category = '${it['category'] ?? ''}';
    final live = it['kind'] == 'live';
    final url = '${it['url'] ?? ''}';
    final sub = category.isEmpty ? channel : '$channel  -  $category';
    return ListTile(
      dense: true,
      onTap: url.isEmpty ? null : () => openTrendLink(context, url),
      leading: CircleAvatar(radius: 14, child: Text('$rank', style: const TextStyle(fontSize: 12))),
      title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(sub, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        Text('${fmtNum(it['count'])} ${live ? 'watching' : 'views'}', style: const TextStyle(fontSize: 12, color: Color(0xFFAAAABB))),
        if (url.isNotEmpty) const Padding(padding: EdgeInsets.only(left: 6), child: Icon(Icons.open_in_new, size: 16, color: Color(0xFF8E8AA3))),
      ]),
    );
  }

  List<Widget> trendingSection(BuildContext context, List channels) {
    final withTrend = channels.where((p) => ((p['trending'] as List?) ?? []).isNotEmpty).toList();
    if (withTrend.isEmpty) return <Widget>[];
    final names = withTrend.map((p) => '${p['name']}').toList();
    final pick = names.contains(trendPick) ? trendPick : names.first;
    final cur = withTrend.firstWhere((p) => '${p['name']}' == pick);
    final items = (cur['trending'] as List);
    return <Widget>[
      const SizedBox(height: 8),
      Text('Trending now', style: Theme.of(context).textTheme.titleMedium),
      Wrap(spacing: 8, children: [
        for (final n in names) ChoiceChip(label: Text(capFirst(n)), selected: n == pick, onSelected: (_) => setState(() => trendPick = n)),
      ]),
      for (var i = 0; i < items.length; i++) trendTile(items[i], i + 1),
    ];
  }

  List<Widget> recentSection(BuildContext context, Map c) {
    final list = (c['recent'] as List?) ?? [];
    if (list.isEmpty) return <Widget>[];
    return <Widget>[
      const SizedBox(height: 8),
      Text('Recent on ${capFirst('${c['name']}')}', style: Theme.of(context).textTheme.titleMedium),
      for (final v in list)
        ListTile(
          dense: true,
          onTap: '${v['url'] ?? ''}'.isEmpty ? null : () => openTrendLink(context, '${v['url']}'),
          title: Text('${v['title']}', maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text('${fmtNum(v['views'])} views, ${fmtNum(v['likes'])} likes, ${fmtNum(v['comments'])} comments'),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final d = data;
    final platforms = (live['platforms'] as List?) ?? [];
    final liveNow = platforms.where((p) => p['live'] == true).toList();
    final hist = (d?['history'] as Map?) ?? {};
    final totals = (d?['totals'] as Map?) ?? {};
    final best = d?['bestPost'] as Map?;
    final channels = (d?['platforms'] as List?) ?? [];
    return RefreshIndicator(
      onRefresh: () async {
        await load();
        await pollLive();
      },
      child: ListView(padding: const EdgeInsets.all(12), children: [
        if (error != null) Padding(padding: const EdgeInsets.only(bottom: 8), child: Text(error!, style: const TextStyle(color: Colors.red))),
        myNumbersCard(context, streamLog),
        const SizedBox(height: 8),
        Row(children: [
          box('Followers', fmtNum(totals['followers'] ?? 0)),
          box('Total views', fmtNum(totals['views'] ?? 0)),
        ]),
        Row(children: [
          box('Likes on recent posts', fmtNum(totals['likesOnRecent'] ?? 0)),
          box('Comments on recent posts', fmtNum(totals['commentsOnRecent'] ?? 0)),
        ]),
        if (growthNote != null) Padding(padding: const EdgeInsets.only(top: 4), child: Text(growthNote!, style: Theme.of(context).textTheme.bodySmall)),
        const SizedBox(height: 4),
        for (final p in channels) platformStatsCard(p as Map),
        ...nicheSection(context),
        ...trendingSection(context, channels),
        const SizedBox(height: 8),
        Text('Your Screamer streams', style: Theme.of(context).textTheme.titleMedium),
        Row(children: [
          box('Streams (30 days)', fmtNum(hist['streams30'] ?? 0)),
          box('Hours live (30 days)', (((hist['seconds30'] ?? 0) as num) / 3600).toStringAsFixed(1)),
          box('Hours live (all)', (((hist['totalSeconds'] ?? 0) as num) / 3600).toStringAsFixed(1)),
        ]),
        if (perPlatform.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text('Platforms you used (last 20 streams)', style: Theme.of(context).textTheme.titleMedium),
          for (final e in perPlatform.entries)
            ListTile(dense: true, leading: PlatformLogo(name: e.key, size: 30), title: Text(e.key), trailing: Text('${e.value.$1} streams, ${fmtHM(e.value.$2)}')),
        ],
        if (best != null) ...[
          const SizedBox(height: 8),
          Text('Best performing post', style: Theme.of(context).textTheme.titleMedium),
          ListTile(title: Text('${best['title']}'), subtitle: Text('${capFirst('${best['platform'] ?? ''}')}  -  ${fmtNum(best['views'])} views, ${fmtNum(best['likes'])} likes, ${fmtNum(best['comments'])} comments')),
        ],
        for (final c in channels) ...recentSection(context, c as Map),
        const SizedBox(height: 12),
        Text(
          d == null ? 'Loading...' : '${d['note'] ?? ''}  Pull down to refresh.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ]),
    );
  }
}

// ---------- Niche profile ----------

class NicheProfileScreen extends StatefulWidget {
  final Map<String, dynamic> overview;
  const NicheProfileScreen({super.key, required this.overview});
  @override
  State<NicheProfileScreen> createState() => _NicheProfileScreenState();
}

class _NicheProfileScreenState extends State<NicheProfileScreen> {
  final niche = TextEditingController();
  final style = TextEditingController();
  final audience = TextEditingController();
  final keywords = TextEditingController();
  final admired = TextEditingController();
  String language = 'en';
  bool saving = false;
  List<String> suggested = [];
  static const languages = {'en': 'English', 'fr': 'French', 'es': 'Spanish', 'pt': 'Portuguese', 'sw': 'Swahili', 'ar': 'Arabic', 'de': 'German', 'hi': 'Hindi'};

  @override
  void initState() {
    super.initState();
    final p = (widget.overview['profile'] as Map?) ?? {};
    niche.text = '${p['niche'] ?? ''}';
    style.text = '${p['style'] ?? ''}';
    audience.text = '${p['audience'] ?? ''}';
    keywords.text = ((p['keywords'] as List?) ?? []).join(', ');
    admired.text = ((p['admired'] as List?) ?? []).join('\n');
    final l = '${p['language'] ?? 'en'}';
    language = languages.containsKey(l) ? l : 'en';
    suggested = ((widget.overview['suggested'] as List?) ?? []).map((e) => '$e').toList();
  }

  @override
  void dispose() {
    niche.dispose();
    style.dispose();
    audience.dispose();
    keywords.dispose();
    admired.dispose();
    super.dispose();
  }

  List<String> splitList(String t, Pattern sep) => t.split(sep).map((e) => e.trim()).where((e) => e.isNotEmpty).toList();

  Future<void> save() async {
    setState(() => saving = true);
    try {
      await Api.call('POST', '/api/niche', {
        'niche': niche.text.trim(),
        'style': style.text.trim(),
        'audience': audience.text.trim(),
        'language': language,
        'keywords': splitList(keywords.text, ','),
        'admired': splitList(admired.text, RegExp(r'[\n,]')),
      });
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        setState(() => saving = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(shortText(friendly(e), 160))));
      }
    }
  }

  Widget field(String label, TextEditingController c, String hint, {int lines = 1}) => Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: TextField(controller: c, minLines: lines, maxLines: lines + 2, decoration: InputDecoration(labelText: label, hintText: hint, border: const OutlineInputBorder())),
      );

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Your niche')),
        body: ListView(padding: const EdgeInsets.all(16), children: [
          const Text('The more Screamer knows about what you make, the better it can show you what is working right now.', style: TextStyle(color: Color(0xFFAAAABB))),
          const SizedBox(height: 14),
          field('What do you make?', niche, 'Example: motivational content'),
          field('Your visual style', style, 'Example: talking head with voiceover, bold captions'),
          field('Who is it for?', audience, 'Example: young people building a better life'),
          DropdownButtonFormField<String>(
            value: language,
            decoration: const InputDecoration(labelText: 'Main language', border: OutlineInputBorder()),
            items: [for (final e in languages.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
            onChanged: (v) => setState(() => language = v ?? 'en'),
          ),
          const SizedBox(height: 12),
          field('Keywords (separate with commas)', keywords, 'motivation, discipline, success, mindset', lines: 2),
          if (suggested.isNotEmpty) ...[
            const Text('From your own videos, tap to add:', style: TextStyle(color: Color(0xFFAAAABB), fontSize: 12)),
            Wrap(spacing: 8, children: [
              for (final w in suggested)
                ActionChip(
                  label: Text(w),
                  onPressed: () => setState(() {
                    final cur = splitList(keywords.text, ',');
                    if (!cur.contains(w)) cur.add(w);
                    keywords.text = cur.join(', ');
                  }),
                ),
            ]),
            const SizedBox(height: 12),
          ],
          field('Creators you admire (YouTube)', admired, 'One per line. Use the @name or the youtube.com/@name link.', lines: 2),
          const SizedBox(height: 4),
          FilledButton(onPressed: saving ? null : save, child: Text(saving ? 'Saving...' : 'Save')),
        ]),
      );
}

// ---------- Create: captions and schedule ----------

class CreateScreen extends StatelessWidget {
  const CreateScreen({super.key});
  @override
  Widget build(BuildContext context) => const DefaultTabController(
        length: 2,
        child: Column(children: [
          TabBar(tabs: [Tab(text: 'Captions'), Tab(text: 'Schedule')]),
          Expanded(child: TabBarView(children: [CaptionsTab(), ScheduleTab()])),
        ]),
      );
}

class CaptionsTab extends StatefulWidget {
  const CaptionsTab({super.key});
  @override
  State<CaptionsTab> createState() => _CaptionsTabState();
}

class _CaptionsTabState extends State<CaptionsTab> with AutomaticKeepAliveClientMixin {
  final topic = TextEditingController();
  String tone = 'fun';
  final Set<String> picked = {'youtube', 'facebook'};
  List results = [];
  String source = '';
  bool busy = false;
  String? error;

  @override
  bool get wantKeepAlive => true;

  void say(String text) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  Future<void> generate() async {
    if (picked.isEmpty) return setState(() => error = 'Pick at least one platform.');
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final r = await Api.call('POST', '/ai/caption', {'topic': topic.text.trim(), 'tone': tone, 'platforms': picked.toList()});
      if (mounted) {
        setState(() {
          results = (r['captions'] as List?) ?? [];
          source = r['source']?.toString() ?? '';
        });
      }
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  String fullText(Map c) {
    final tags = ((c['hashtags'] as List?) ?? []).join(' ');
    return tags.isEmpty ? '${c['text']}' : '${c['text']}\n$tags';
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return ListView(padding: const EdgeInsets.all(12), children: [
      const Text('Tell me what your live or post is about. I write a title or caption and hashtags for each platform. Copy it and paste it into the app.'),
      const SizedBox(height: 8),
      TextField(controller: topic, maxLines: 2, decoration: const InputDecoration(labelText: 'What is it about?', border: OutlineInputBorder())),
      const SizedBox(height: 8),
      Row(children: [
        const Text('Tone: '),
        DropdownButton<String>(
          value: tone,
          items: const [
            DropdownMenuItem(value: 'fun', child: Text('Fun')),
            DropdownMenuItem(value: 'hype', child: Text('Hype')),
            DropdownMenuItem(value: 'professional', child: Text('Professional')),
            DropdownMenuItem(value: 'calm', child: Text('Calm')),
          ],
          onChanged: (v) => setState(() => tone = v ?? 'fun'),
        ),
      ]),
      Wrap(spacing: 6, children: [
        for (final n in platformNames)
          FilterChip(label: Text(n), selected: picked.contains(n), onSelected: (v) => setState(() => v ? picked.add(n) : picked.remove(n))),
      ]),
      if (error != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(error!, style: const TextStyle(color: Colors.red))),
      const SizedBox(height: 8),
      FilledButton(onPressed: busy ? null : generate, child: Text(busy ? 'Writing...' : 'Write captions')),
      if (results.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(source == 'ai' ? 'Written by AI.' : 'Written by the free basic writer. AI writing switches on later.', style: Theme.of(context).textTheme.bodySmall),
        ),
      for (final c in results)
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('${c['platform']}  (${c['label']})', style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: 4),
              SelectableText(fullText(c as Map)),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  icon: const Icon(Icons.copy, size: 18),
                  label: const Text('Copy'),
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: fullText(c)));
                    say('Copied');
                  },
                ),
              ),
            ]),
          ),
        ),
    ]);
  }
}

class ScheduleTab extends StatefulWidget {
  const ScheduleTab({super.key});
  @override
  State<ScheduleTab> createState() => _ScheduleTabState();
}

class _ScheduleTabState extends State<ScheduleTab> with AutomaticKeepAliveClientMixin {
  List items = [];
  String? error;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    load();
  }

  void say(String text) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  Future<void> load() async {
    try {
      final r = await Api.call('GET', '/schedules');
      if (mounted) {
        setState(() {
          items = (r['schedules'] as List?) ?? [];
          error = null;
        });
      }
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    }
  }

  Future<void> add() async {
    final titleC = TextEditingController();
    final picked = <String>{};
    DateTime? when;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, setL) => AlertDialog(
          title: const Text('New scheduled stream'),
          content: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              TextField(controller: titleC, decoration: const InputDecoration(labelText: 'Title')),
              const SizedBox(height: 12),
              Wrap(spacing: 6, children: [
                for (final n in platformNames)
                  FilterChip(label: Text(n), selected: picked.contains(n), onSelected: (v) => setL(() => v ? picked.add(n) : picked.remove(n))),
              ]),
              const SizedBox(height: 12),
              OutlinedButton(
                onPressed: () async {
                  final now = DateTime.now();
                  final d = await showDatePicker(context: c, initialDate: now, firstDate: now, lastDate: now.add(const Duration(days: 365)));
                  if (d == null) return;
                  final t = await showTimePicker(context: c, initialTime: TimeOfDay.fromDateTime(now.add(const Duration(hours: 1))));
                  if (t == null) return;
                  setL(() => when = DateTime(d.year, d.month, d.day, t.hour, t.minute));
                },
                child: Text(when == null ? 'Pick date and time' : fmtWhen(when!)),
              ),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Save')),
          ],
        ),
      ),
    );
    if (ok != true) return;
    if (when == null) return say('Pick a date and time first.');
    try {
      await Api.call('POST', '/schedules', {'title': titleC.text.trim(), 'startAt': when!.toUtc().toIso8601String(), 'platforms': picked.toList()});
      say('Saved. You will get a reminder 10 minutes before.');
      await load();
    } catch (e) {
      say(e.toString());
    }
  }

  Future<void> remove(String id) async {
    try {
      await Api.call('DELETE', '/schedules/$id');
      await load();
    } catch (e) {
      say(e.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return RefreshIndicator(
      onRefresh: load,
      child: ListView(padding: const EdgeInsets.all(12), children: [
        const Text('Plan your streams. You get a reminder 10 minutes before. Use Share to send the time to your viewers.'),
        const SizedBox(height: 8),
        FilledButton.icon(onPressed: add, icon: const Icon(Icons.add), label: const Text('New scheduled stream')),
        if (error != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(error!, style: const TextStyle(color: Colors.red))),
        if (items.isEmpty && error == null) const Padding(padding: EdgeInsets.only(top: 16), child: Text('Nothing scheduled yet.')),
        for (final s in items)
          Card(
            child: ListTile(
              title: Text('${s['title']}'),
              subtitle: Text('${fmtWhen(DateTime.parse('${s['startAt']}').toLocal())}\n${((s['platforms'] as List?) ?? []).join(', ')}'),
              isThreeLine: true,
              trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                IconButton(
                  icon: const Icon(Icons.share),
                  onPressed: () async {
                    final when = fmtWhen(DateTime.parse('${s['startAt']}').toLocal());
                    await Clipboard.setData(ClipboardData(text: "I'm going live: ${s['title']} on $when. Join me on ${((s['platforms'] as List?) ?? []).join(', ')}!"));
                    say('Copied. Paste it anywhere to tell your viewers.');
                  },
                ),
                IconButton(icon: const Icon(Icons.delete_outline), onPressed: () => remove('${s['id']}')),
              ]),
            ),
          ),
      ]),
    );
  }
}
