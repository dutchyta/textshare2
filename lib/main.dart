import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

const int discoveryPort = 45454;

void main() => runApp(const App());

class App extends StatelessWidget {
  const App({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'TextShare',
        theme: ThemeData(colorSchemeSeed: Colors.teal, useMaterial3: true),
        home: const HomePage(),
      );
}

class Peer {
  final String id;
  String name;
  String ip;
  int port;
  DateTime seen;
  Peer(this.id, this.name, this.ip, this.port, this.seen);
}

class Incoming {
  final String from;
  final String text;
  final DateTime time;
  Incoming(this.from, this.text, this.time);
}

class Net extends ChangeNotifier {
  final String id = List.generate(12, (_) => Random().nextInt(16).toRadixString(16)).join();
  late final String name;
  final Map<String, Peer> peers = {};
  final List<Incoming> inbox = [];
  String? error;

  HttpServer? _server;
  RawDatagramSocket? _udp;
  Timer? _timer;

  Future<void> start() async {
    final suffix = Random().nextInt(9000) + 1000;
    name = Platform.isAndroid ? 'Android-$suffix' : Platform.localHostname;
    try {
      await _startHttp();
      await _startUdp();
    } catch (e) {
      error = 'Ошибка запуска: $e';
      notifyListeners();
    }
  }

  Future<void> _startHttp() async {
    _server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    _server!.listen((req) async {
      try {
        if (req.method == 'POST' && req.uri.path == '/message') {
          final body = await utf8.decoder.bind(req).join();
          final j = jsonDecode(body) as Map<String, dynamic>;
          inbox.insert(0, Incoming('${j['from'] ?? '?'}', '${j['text'] ?? ''}', DateTime.now()));
          notifyListeners();
          req.response.statusCode = 200;
        } else {
          req.response.statusCode = 404;
        }
      } catch (_) {
        req.response.statusCode = 400;
      }
      await req.response.close();
    });
  }

  Future<void> _startUdp() async {
    _udp = await RawDatagramSocket.bind(InternetAddress.anyIPv4, discoveryPort, reuseAddress: true);
    _udp!.broadcastEnabled = true;
    _udp!.listen((event) {
      if (event != RawSocketEvent.read) return;
      final d = _udp!.receive();
      if (d == null) return;
      try {
        final j = jsonDecode(utf8.decode(d.data)) as Map<String, dynamic>;
        if (j['app'] != 'textshare' || j['id'] == id) return;
        final pid = j['id'] as String;
        final existing = peers[pid];
        if (existing == null) {
          peers[pid] = Peer(pid, j['name'] as String, d.address.address, j['port'] as int, DateTime.now());
          notifyListeners();
        } else {
          existing
            ..name = j['name'] as String
            ..ip = d.address.address
            ..port = j['port'] as int
            ..seen = DateTime.now();
        }
      } catch (_) {}
    });
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _tick());
    _tick();
  }

  Future<void> _tick() async {
    // Объявляем себя
    final data = utf8.encode(jsonEncode({'app': 'textshare', 'id': id, 'name': name, 'port': _server!.port}));
    final targets = <String>{'255.255.255.255'};
    try {
      for (final ni in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
        for (final a in ni.addresses) {
          final p = a.address.split('.');
          if (p.length == 4) targets.add('${p[0]}.${p[1]}.${p[2]}.255');
        }
      }
    } catch (_) {}
    for (final t in targets) {
      try {
        _udp?.send(data, InternetAddress(t), discoveryPort);
      } catch (_) {}
    }
    // Убираем пропавшие устройства
    final before = peers.length;
    peers.removeWhere((_, p) => DateTime.now().difference(p.seen).inSeconds > 8);
    if (peers.length != before) notifyListeners();
  }

  Future<String?> send(Peer p, String text) async {
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    try {
      final r = await c.postUrl(Uri.parse('http://${p.ip}:${p.port}/message'));
      r.headers.contentType = ContentType.json;
      r.add(utf8.encode(jsonEncode({'from': name, 'text': text})));
      final resp = await r.close();
      await resp.drain();
      return resp.statusCode == 200 ? null : 'Ошибка ${resp.statusCode}';
    } catch (e) {
      return 'Не удалось отправить: $e';
    } finally {
      c.close();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _udp?.close();
    _server?.close(force: true);
    super.dispose();
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final net = Net();

  @override
  void initState() {
    super.initState();
    net.start();
  }

  @override
  void dispose() {
    net.dispose();
    super.dispose();
  }

  void _toast(String s) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));

  Future<void> _sendTo(Peer p) async {
    final ctrl = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Отправить на ${p.name}'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          minLines: 3,
          maxLines: 8,
          decoration: const InputDecoration(border: OutlineInputBorder(), hintText: 'Текст'),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              final d = await Clipboard.getData('text/plain');
              if (d?.text != null) ctrl.text = d!.text!;
            },
            child: const Text('Вставить'),
          ),
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text), child: const Text('Отправить')),
        ],
      ),
    );
    if (text == null || text.isEmpty) return;
    final err = await net.send(p, text);
    if (mounted) _toast(err ?? 'Отправлено');
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: net,
      builder: (context, _) {
        final peers = net.peers.values.toList()..sort((a, b) => a.name.compareTo(b.name));
        return Scaffold(
          appBar: AppBar(title: const Text('TextShare')),
          body: ListView(
            padding: const EdgeInsets.all(12),
            children: [
              if (net.error != null)
                Card(color: Colors.red.shade100, child: Padding(padding: const EdgeInsets.all(12), child: Text(net.error!))),
              Text('Устройства в сети', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 8),
              if (peers.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 16),
                  child: Text('Поиск... Запустите приложение на другом устройстве в этой же Wi-Fi сети.'),
                ),
              for (final p in peers)
                Card(
                  child: ListTile(
                    leading: Icon(p.name.startsWith('Android') ? Icons.phone_android : Icons.computer),
                    title: Text(p.name),
                    subtitle: Text('${p.ip}:${p.port}'),
                    trailing: const Icon(Icons.send),
                    onTap: () => _sendTo(p),
                  ),
                ),
              const SizedBox(height: 20),
              Text('Полученное', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 8),
              if (net.inbox.isEmpty) const Text('Пока ничего нет.'),
              for (final m in net.inbox)
                Card(
                  child: ListTile(
                    title: SelectableText(m.text),
                    subtitle: Text('от ${m.from}, ${m.time.hour.toString().padLeft(2, '0')}:${m.time.minute.toString().padLeft(2, '0')}'),
                    trailing: IconButton(
                      icon: const Icon(Icons.copy),
                      tooltip: 'Копировать',
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: m.text));
                        _toast('Скопировано');
                      },
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
