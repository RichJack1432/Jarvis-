import 'dart:async';
import 'dart:convert';
import 'package:android_intent_plus/android_intent.dart';
import 'package:flutter/material.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:http/http.dart' as http;
import 'package:permission_handler/permission_handler.dart';
import 'package:porcupine_flutter/porcupine.dart';
import 'package:porcupine_flutter/porcupine_error.dart';
import 'package:porcupine_flutter/porcupine_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:torch_light/torch_light.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

const kModel = 'gemini-flash-latest';

Map<String, dynamic> fn(String n, String d, Map<String, dynamic> props, List<String> req) => {
      'name': n,
      'description': d,
      'parameters': {'type': 'OBJECT', 'properties': props, 'required': req},
    };

final kTools = <Map<String, dynamic>>[
  fn('set_alarm', 'Set an alarm for a time of day (24-hour format).',
      {'hour': {'type': 'INTEGER'}, 'minute': {'type': 'INTEGER'}, 'label': {'type': 'STRING'}}, ['hour', 'minute']),
  fn('set_timer', 'Start a countdown timer.', {'seconds': {'type': 'INTEGER'}, 'label': {'type': 'STRING'}}, ['seconds']),
  fn('call_number', 'Open the phone dialer with a phone number.', {'number': {'type': 'STRING'}}, ['number']),
  fn('send_text', 'Open the messages app with a prefilled text.',
      {'number': {'type': 'STRING'}, 'message': {'type': 'STRING'}}, ['number', 'message']),
  fn('open_url', 'Open a website.', {'url': {'type': 'STRING'}}, ['url']),
  fn('web_search', 'Search Google for something.', {'query': {'type': 'STRING'}}, ['query']),
  fn('navigate', 'Show a place or directions in Google Maps.', {'place': {'type': 'STRING'}}, ['place']),
  fn('flashlight', 'Turn the flashlight on or off.', {'on': {'type': 'BOOLEAN'}}, ['on']),
];

Future<String> openUri(Uri u) async {
  final ok = await launchUrl(u, mode: LaunchMode.externalApplication);
  return ok ? 'Done.' : 'Could not open it.';
}

Future<String> runTool(String name, Map<String, dynamic> a) async {
  try {
    switch (name) {
      case 'set_alarm':
        await AndroidIntent(action: 'android.intent.action.SET_ALARM', arguments: <String, dynamic>{
          'android.intent.extra.alarm.HOUR': (a['hour'] as num).toInt(),
          'android.intent.extra.alarm.MINUTES': (a['minute'] as num).toInt(),
          'android.intent.extra.alarm.MESSAGE': (a['label'] ?? 'Jarvis').toString(),
          'android.intent.extra.alarm.SKIP_UI': true,
        }).launch();
        return 'Alarm set.';
      case 'set_timer':
        await AndroidIntent(action: 'android.intent.action.SET_TIMER', arguments: <String, dynamic>{
          'android.intent.extra.alarm.LENGTH': (a['seconds'] as num).toInt(),
          'android.intent.extra.alarm.MESSAGE': (a['label'] ?? 'Jarvis').toString(),
          'android.intent.extra.alarm.SKIP_UI': true,
        }).launch();
        return 'Timer started.';
      case 'call_number':
        return await openUri(Uri(scheme: 'tel', path: a['number'].toString()));
      case 'send_text':
        return await openUri(Uri.parse('sms:${a['number']}?body=${Uri.encodeComponent(a['message'].toString())}'));
      case 'open_url':
        return await openUri(Uri.parse(a['url'].toString()));
      case 'web_search':
        return await openUri(Uri.parse('https://www.google.com/search?q=${Uri.encodeComponent(a['query'].toString())}'));
      case 'navigate':
        return await openUri(Uri.parse('https://www.google.com/maps/search/?api=1&query=${Uri.encodeComponent(a['place'].toString())}'));
      case 'flashlight':
        await Permission.camera.request();
        if (a['on'] == true) {
          await TorchLight.enableTorch();
        } else {
          await TorchLight.disableTorch();
        }
        return 'Done.';
    }
    return 'Unknown tool.';
  } catch (e) {
    return 'Failed: $e';
  }
}

void main() => runApp(const JarvisApp());

class JarvisApp extends StatelessWidget {
  const JarvisApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Jarvis',
        debugShowCheckedModeBanner: false,
        theme: ThemeData.dark(useMaterial3: true).copyWith(scaffoldBackgroundColor: const Color(0xFF060D16)),
        home: const Home(),
      );
}

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  final stt = SpeechToText();
  final tts = FlutterTts();
  PorcupineManager? pm;
  final history = <Map<String, dynamic>>[];
  final log = <MapEntry<bool, String>>[];
  String status = 'Starting...';
  bool busy = false;
  String apiKey = '';
  String picoKey = '';

  @override
  void initState() {
    super.initState();
    _boot();
  }

  void _setStatus(String s) {
    if (mounted) setState(() => status = s);
  }

  void _add(bool me, String t) {
    if (mounted) setState(() => log.add(MapEntry(me, t)));
  }

  Future<void> _boot() async {
    final p = await SharedPreferences.getInstance();
    apiKey = p.getString('gemini') ?? '';
    picoKey = p.getString('pico') ?? '';
    if (apiKey.isEmpty || picoKey.isEmpty) {
      _setStatus('Add your keys with the gear icon');
      WidgetsBinding.instance.addPostFrameCallback((_) => _settings());
    } else {
      await _start();
    }
  }

  Future<void> _start() async {
    if (!(await Permission.microphone.request()).isGranted) {
      _setStatus('Microphone permission needed');
      return;
    }
    await WakelockPlus.enable();
    await tts.awaitSpeakCompletion(true);
    await tts.setLanguage('en-US');
    await tts.setPitch(0.8);
    await tts.setSpeechRate(0.5);
    await stt.initialize();
    if (picoKey.toLowerCase() == 'none') {
      _setStatus('Tap the orb to talk');
      return;
    }
    try {
      await pm?.delete();
      pm = await PorcupineManager.fromBuiltInKeywords(
        picoKey,
        [BuiltInKeyword.JARVIS],
        (int i) => _onWake(),
        errorCallback: (PorcupineException e) => _setStatus('Wake word error: ${e.message}'),
      );
      await pm!.start();
      _setStatus('Say Hey Jarvis, or tap the orb');
    } on PorcupineException catch (e) {
      _setStatus('Wake word error. Tap the orb to talk');
    }
  }

  Future<String> _listenOnce() async {
    final c = Completer<String>();
    var words = '';
    await stt.listen(
      onResult: (r) {
        words = r.recognizedWords;
        if (r.finalResult && !c.isCompleted) c.complete(words);
      },
      listenFor: const Duration(seconds: 12),
      pauseFor: const Duration(seconds: 3),
    );
    final out = await c.future.timeout(const Duration(seconds: 16), onTimeout: () => words);
    await stt.stop();
    return out;
  }

  Future<String> _ask(String text) async {
    if (history.length > 30) history.clear();
    history.add({'role': 'user', 'parts': [{'text': text}]});
    final system = 'You are JARVIS, a witty, loyal voice assistant like the AI from Iron Man. '
        'Your replies are spoken aloud: keep them to 1-3 short sentences, plain text, no markdown or emojis. '
        'Use the tools to control the phone when asked. The current local date and time is ${DateTime.now()}. '
        'For alarms, work out the exact hour and minute.';
    for (var i = 0; i < 5; i++) {
      final res = await http.post(
        Uri.parse('https://generativelanguage.googleapis.com/v1beta/models/$kModel:generateContent'),
        headers: {'x-goog-api-key': apiKey, 'content-type': 'application/json'},
        body: jsonEncode({
          'systemInstruction': {'parts': [{'text': system}]},
          'tools': [{'functionDeclarations': kTools}],
          'contents': history,
        }),
      );
      if (res.statusCode != 200) {
        history.removeLast();
        throw Exception('API ${res.statusCode}: ${utf8.decode(res.bodyBytes)}');
      }
      final data = jsonDecode(utf8.decode(res.bodyBytes));
      final cands = data['candidates'] as List?;
      if (cands == null || cands.isEmpty) return 'Sorry, I have no answer for that.';
      final content = cands[0]['content'] as Map<String, dynamic>?;
      final parts = (content?['parts'] as List?) ?? [];
      history.add({'role': 'model', 'parts': parts});
      final calls = parts.where((p) => p['functionCall'] != null).toList();
      if (calls.isEmpty) {
        final t = parts.where((p) => p['text'] != null).map((p) => p['text']).join(' ').toString();
        return t.isEmpty ? 'Done.' : t;
      }
      final results = <Map<String, dynamic>>[];
      for (final c in calls) {
        final fc = c['functionCall'];
        final out = await runTool(fc['name'], Map<String, dynamic>.from(fc['args'] ?? {}));
        results.add({
          'functionResponse': {'name': fc['name'], 'response': {'result': out}}
        });
      }
      history.add({'role': 'user', 'parts': results});
    }
    return 'Done.';
  }

  Future<void> _onWake() async {
    if (busy) return;
    busy = true;
    try {
      await pm?.stop();
      _setStatus('Listening...');
      await tts.speak('Yes?');
      final said = await _listenOnce();
      if (said.trim().isNotEmpty) {
        _add(true, said);
        _setStatus('Thinking...');
        final reply = await _ask(said);
        _add(false, reply);
        _setStatus('Speaking...');
        await tts.speak(reply);
      }
    } catch (e) {
      _add(false, 'Error: $e');
      await tts.speak('Sorry, something went wrong.');
    }
    busy = false;
    try {
      await pm?.start();
    } catch (e) {}
    _setStatus(picoKey.toLowerCase() == 'none' ? 'Tap the orb to talk' : 'Say Hey Jarvis, or tap the orb');
  }

  void _settings() {
    final a = TextEditingController(text: apiKey);
    final b = TextEditingController(text: picoKey);
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('Keys'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(controller: a, decoration: const InputDecoration(labelText: 'Google Gemini API key')),
          TextField(controller: b, decoration: const InputDecoration(labelText: 'Picovoice key (or none)')),
        ]),
        actions: [
          TextButton(
            onPressed: () async {
              final p = await SharedPreferences.getInstance();
              apiKey = a.text.trim();
              picoKey = b.text.trim();
              await p.setString('gemini', apiKey);
              await p.setString('pico', picoKey);
              if (ctx.mounted) Navigator.pop(ctx);
              await _start();
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('JARVIS', style: TextStyle(letterSpacing: 6, fontSize: 16)),
        centerTitle: true,
        backgroundColor: Colors.transparent,
        actions: [IconButton(icon: const Icon(Icons.settings), onPressed: _settings)],
      ),
      body: SafeArea(
        child: Column(children: [
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                for (final m in log)
                  Align(
                    alignment: m.key ? Alignment.centerRight : Alignment.centerLeft,
                    child: Container(
                      margin: const EdgeInsets.only(bottom: 10),
                      padding: const EdgeInsets.all(12),
                      constraints: const BoxConstraints(maxWidth: 300),
                      decoration: BoxDecoration(
                        color: m.key ? const Color(0xFF112A40) : const Color(0xFF0D1A28),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Text(m.value),
                    ),
                  ),
              ],
            ),
          ),
          Text(status, style: const TextStyle(color: Color(0xFF7F98B0))),
          const SizedBox(height: 12),
          GestureDetector(
            onTap: _onWake,
            child: Container(
              width: 88,
              height: 88,
              margin: const EdgeInsets.only(bottom: 24),
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(center: Alignment(-0.3, -0.4), colors: [Color(0xFFFFFFFF), Color(0xFF35B6FF), Color(0xFF06518F)], stops: [0, 0.5, 1]),
                boxShadow: [BoxShadow(color: Color(0x7335B6FF), blurRadius: 30)],
              ),
            ),
          ),
        ]),
      ),
    );
  }
}
