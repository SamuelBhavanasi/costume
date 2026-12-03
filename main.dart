import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:android_intent_plus/android_intent.dart';
import 'package:flutter/material.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:notification_listener_service/notification_listener_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:url_launcher/url_launcher.dart';

void main() => runApp(const MaterialApp(title: 'Costume', home: Home()));

class Command {
  Command(this.phrase, this.type, this.value);
  String phrase, type, value; // type: say | open | call
  Map<String, String> toJson() => {'phrase': phrase, 'type': type, 'value': value};
  static Command fromJson(Map<String, dynamic> j) =>
      Command(j['phrase'], j['type'], j['value']);
}

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  final speech = SpeechToText();
  final tts = FlutterTts();
  String name = 'Costume';
  String status = 'Starting...';
  List<Command> commands = [];
  bool ready = false, speaking = false, awake = false;
  Timer? loop;
  StreamSubscription? notes;

  @override
  void initState() {
    super.initState();
    setup();
  }

  @override
  void dispose() {
    loop?.cancel();
    notes?.cancel();
    speech.stop();
    super.dispose();
  }

  Future<void> setup() async {
    final p = await SharedPreferences.getInstance();
    name = p.getString('name') ?? 'Costume';
    commands = (jsonDecode(p.getString('commands') ?? '[]') as List)
        .map((e) => Command.fromJson(e))
        .toList();
    await tts.awaitSpeakCompletion(true);
    ready = await speech.initialize();
    if (Platform.isAndroid) await startNotifications();
    await say(ready ? 'Hello, I am $name' : 'Please allow microphone access');
    // Restarts listening while the app is open.
    loop = Timer.periodic(const Duration(seconds: 1), (_) => listen());
  }

  Future<void> save() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('name', name);
    await p.setString('commands', jsonEncode(commands));
    if (mounted) setState(() {});
  }

  Future<void> say(String text) async {
    speaking = true;
    await speech.stop();
    if (mounted) setState(() => status = text);
    await tts.speak(text);
    speaking = false;
  }

  Future<void> listen() async {
    if (!ready || speaking || speech.isListening) return;
    await speech.listen(onResult: (r) {
      if (r.finalResult) hear(r.recognizedWords.toLowerCase().trim());
    });
  }

  Future<void> hear(String words) async {
    final wake = name.toLowerCase();
    if (words.contains(wake)) {
      final rest = words.substring(words.indexOf(wake) + wake.length).trim();
      if (rest.isEmpty) {
        awake = true;
        await say('Yes, I am listening');
      } else {
        await run(rest);
      }
    } else if (awake) {
      await run(words);
    }
  }

  Future<void> run(String text) async {
    awake = false;
    for (final c in commands) {
      if (text == c.phrase) return perform(c);
    }

    var m = RegExp(r'(?:alarm|wake me)(?: up)?.*?(\d{1,2})(?:[: ](\d{2}))?\s*(a\.?m\.?|p\.?m\.?)?')
        .firstMatch(text);
    if (m != null) {
      var hour = int.parse(m[1]!);
      final minute = int.parse(m[2] ?? '0');
      final half = m[3] ?? '';
      if (half.startsWith('p') && hour < 12) hour += 12;
      if (half.startsWith('a') && hour == 12) hour = 0;
      if (hour > 23 || minute > 59) return say('That time is not valid');
      return setAlarm(hour, minute, text.contains('every day'));
    }

    m = RegExp(r'^change your name to (.+)$').firstMatch(text);
    if (m != null) {
      name = m[1]!;
      await save();
      return say('My name is now $name');
    }

    // "when I say good night reply sleep well" (also edits an existing one)
    m = RegExp(r'^when i say (.+?) reply (.+)$').firstMatch(text);
    if (m != null) {
      commands.removeWhere((c) => c.phrase == m![1]);
      commands.add(Command(m[1]!, 'say', m[2]!));
      await save();
      return say('Command saved');
    }

    m = RegExp(r'^delete command (.+)$').firstMatch(text);
    if (m != null) {
      final before = commands.length;
      commands.removeWhere((c) => c.phrase == m![1]);
      await save();
      return say(commands.length < before ? 'Deleted' : 'I could not find it');
    }

    if (text.contains('time')) {
      return say('It is ${TimeOfDay.now().format(context)}');
    }
    await say('Sorry, I do not know that yet');
  }

  Future<void> setAlarm(int hour, int minute, bool daily) async {
    final time = '$hour:${minute.toString().padLeft(2, '0')}';
    if (Platform.isAndroid) {
      await AndroidIntent(
        action: 'android.intent.action.SET_ALARM',
        arguments: {
          'android.intent.extra.alarm.HOUR': hour,
          'android.intent.extra.alarm.MINUTES': minute,
          'android.intent.extra.alarm.MESSAGE': '$name wake up',
          'android.intent.extra.alarm.SKIP_UI': true,
          if (daily) 'android.intent.extra.alarm.DAYS': <int>[1, 2, 3, 4, 5, 6, 7],
        },
      ).launch();
      await say('Alarm requested for $time');
    } else {
      // Needs a Shortcut named "Costume Alarm" (see README).
      await say('Sending $time to Shortcuts');
      await open('shortcuts://run-shortcut?name=Costume%20Alarm&input=text&text=$time');
    }
  }

  Future<void> open(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null ||
        !await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      await say('I could not open that');
    }
  }

  Future<void> perform(Command c) async {
    if (c.type == 'say') return say(c.value);
    await open(c.type == 'call' ? 'tel:${c.value}' : c.value);
  }

  Future<void> startNotifications() async {
    if (!await NotificationListenerService.isPermissionGranted()) {
      await NotificationListenerService.requestPermission();
    }
    if (!await NotificationListenerService.isPermissionGranted()) return;
    notes = NotificationListenerService.notificationsStream.listen((n) {
      if (n.hasRemoved == true || speaking) return;
      if (n.packageName?.contains('costume') == true) return;
      say('New notification. ${n.title ?? ''}. ${n.content ?? ''}');
    });
  }

  Future<void> edit([Command? old]) async {
    final phrase = TextEditingController(text: old?.phrase);
    final value = TextEditingController(text: old?.value);
    var type = old?.type ?? 'say';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: Text(old == null ? 'New command' : 'Edit command'),
          content: SingleChildScrollView(
            child: Column(children: [
              TextField(controller: phrase, decoration: const InputDecoration(labelText: 'When I say')),
              DropdownButton<String>(
                value: type,
                isExpanded: true,
                items: const [
                  DropdownMenuItem(value: 'say', child: Text('Reply with')),
                  DropdownMenuItem(value: 'open', child: Text('Open link')),
                  DropdownMenuItem(value: 'call', child: Text('Dial number')),
                ],
                onChanged: (v) => set(() => type = v!),
              ),
              TextField(controller: value, decoration: const InputDecoration(labelText: 'Reply, link or number')),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save')),
          ],
        ),
      ),
    );
    if (ok != true || phrase.text.trim().isEmpty) return;
    if (old != null) commands.remove(old);
    commands.add(Command(phrase.text.toLowerCase().trim(), type, value.text.trim()));
    await save();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(name)),
        floatingActionButton: FloatingActionButton(onPressed: () => edit(), child: const Icon(Icons.add)),
        body: ListView(children: [
          Padding(padding: const EdgeInsets.all(24), child: Text(status, style: const TextStyle(fontSize: 20))),
          for (final c in commands)
            ListTile(
              title: Text(c.phrase),
              subtitle: Text('${c.type}: ${c.value}'),
              onTap: () => edit(c),
              trailing: IconButton(
                icon: const Icon(Icons.delete),
                onPressed: () {
                  commands.remove(c);
                  save();
                },
              ),
            ),
        ]),
      );
}
