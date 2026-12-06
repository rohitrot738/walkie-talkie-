// Offline mode: is phone par hi walkie server chalta hai (bina internet ke).
// Doosre phone isi Wi-Fi / hotspot par judkar baat karte hain; awaaz WebRTC se seedhe phone-se-phone jaati hai.
//
// Ye server Socket.IO (Engine.IO v4, sirf WebSocket) ka chhota sa hissa bolta hai, isliye
// app ka socket_io_client aur radio bridge bina badlav ke isse jud jaate hain.
// Room / speaker logic bilkul server.js jaisa hai.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

const lanPort = 8642;
const discoveryPort = 8643;
const _probe = 'WALKIE?';
const _reply = 'WALKIE!';

class _Client {
  _Client(this.id, this.ws);
  final String id;
  final WebSocket ws;
  String? room;
  bool connected = false; // Socket.IO "40" mila ya nahi
  DateTime lastSeen = DateTime.now();

  void send(String packet) {
    try {
      ws.add(packet);
    } catch (_) {}
  }

  void emit(String event, [Object? arg]) => send('42${jsonEncode([event, if (arg != null || event == 'speaker') arg])}');
}

class LanServer {
  HttpServer? _http;
  RawDatagramSocket? _udp;
  Timer? _ping;
  final Map<String, _Client> _clients = {};
  final Map<String, Set<String>> _rooms = {};
  final Map<String, String> _speakers = {};
  final _rnd = Random.secure();

  bool get running => _http != null;
  int get clientCount => _clients.length;

  String _newId() => base64Url.encode(List<int>.generate(15, (_) => _rnd.nextInt(256)));

  Future<void> start({int port = lanPort}) async {
    if (running) return;
    final http = await HttpServer.bind(InternetAddress.anyIPv4, port, shared: true);
    _http = http;
    http.listen(_onRequest, onError: (_) {});
    _ping = Timer.periodic(const Duration(seconds: 20), (_) {
      final now = DateTime.now();
      for (final c in _clients.values.toList()) {
        if (now.difference(c.lastSeen) > const Duration(seconds: 50)) {
          c.ws.close();
          _remove(c);
        } else {
          c.send('2');
        }
      }
    });
    try {
      final udp = await RawDatagramSocket.bind(InternetAddress.anyIPv4, discoveryPort, reuseAddress: true);
      _udp = udp;
      udp.listen((e) {
        if (e != RawSocketEvent.read) return;
        final d = udp.receive();
        if (d != null && utf8.decode(d.data, allowMalformed: true) == _probe) {
          udp.send(utf8.encode('$_reply$port'), d.address, d.port);
        }
      });
    } catch (_) {
      // discovery na chale to bhi IP daal kar juda ja sakta hai
    }
  }

  Future<void> stop() async {
    _ping?.cancel();
    _ping = null;
    _udp?.close();
    _udp = null;
    for (final c in _clients.values.toList()) {
      await c.ws.close();
    }
    _clients.clear();
    _rooms.clear();
    _speakers.clear();
    await _http?.close(force: true);
    _http = null;
  }

  Future<void> _onRequest(HttpRequest req) async {
    final path = req.uri.path;
    if (path == '/health') {
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'ok': true, 'app': 'walkie', 'lan': true}));
      await req.response.close();
      return;
    }
    if (path.startsWith('/socket.io') && WebSocketTransformer.isUpgradeRequest(req)) {
      final ws = await WebSocketTransformer.upgrade(req);
      _accept(ws);
      return;
    }
    req.response.statusCode = path.startsWith('/socket.io') ? 400 : 404;
    req.response.write('Walkie offline server: sirf WebSocket clients');
    await req.response.close();
  }

  void _accept(WebSocket ws) {
    final c = _Client(_newId(), ws);
    _clients[c.id] = c;
    c.send('0${jsonEncode({'sid': c.id, 'upgrades': [], 'pingInterval': 20000, 'pingTimeout': 30000, 'maxPayload': 1000000})}');
    ws.listen(
      (msg) {
        if (msg is String) _onPacket(c, msg);
      },
      onDone: () => _remove(c),
      onError: (_) => _remove(c),
      cancelOnError: true,
    );
  }

  void _remove(_Client c) {
    if (_clients.remove(c.id) == null) return;
    _leave(c);
  }

  void _onPacket(_Client c, String p) {
    c.lastSeen = DateTime.now();
    if (p.isEmpty) return;
    switch (p[0]) {
      case '2': // client ping
        c.send('3');
        return;
      case '3': // pong
        return;
      case '1': // close
        c.ws.close();
        _remove(c);
        return;
      case '4':
        _onSocketIo(c, p.substring(1));
    }
  }

  void _onSocketIo(_Client c, String p) {
    if (p.isEmpty) return;
    final type = p[0];
    var rest = p.substring(1);
    // namespace "/xyz," — sirf default namespace support hai
    if (rest.startsWith('/')) {
      final i = rest.indexOf(',');
      rest = i < 0 ? '' : rest.substring(i + 1);
    }
    if (type == '0') {
      c.connected = true;
      c.send('40${jsonEncode({'sid': c.id})}');
      return;
    }
    if (type == '1') {
      _leave(c);
      return;
    }
    if (type != '2' || !c.connected) return;
    final m = RegExp(r'^(\d*)(.*)$', dotAll: true).firstMatch(rest)!;
    final ackId = m.group(1)!.isEmpty ? null : int.parse(m.group(1)!);
    List args;
    try {
      args = jsonDecode(m.group(2)!) as List;
    } catch (_) {
      return;
    }
    if (args.isEmpty || args[0] is! String) return;
    void ack(Object? v) {
      if (ackId != null) c.send('43$ackId${jsonEncode([v])}');
    }

    final data = args.length > 1 ? args[1] : null;
    switch (args[0]) {
      case 'join':
        ack(_join(c, data));
      case 'signal':
        if (data is Map && data['to'] is String) {
          _clients[data['to']]?.emit('signal', {'from': c.id, 'data': data['data']});
        }
      case 'ptt-start':
        final room = c.room;
        final cur = room == null ? null : _speakers[room];
        if (room == null || (cur != null && cur != c.id)) {
          ack(false);
        } else {
          _speakers[room] = c.id;
          _toRoom(room, 'speaker', c.id);
          ack(true);
        }
      case 'ptt-stop':
        final room = c.room;
        if (room != null && _speakers[room] == c.id) {
          _speakers.remove(room);
          _toRoom(room, 'speaker', null);
        }
    }
  }

  Map<String, Object?> _join(_Client c, Object? arg) {
    final Object? freq = arg is Map ? arg['freq'] : arg;
    final pin = arg is Map && arg['pin'] is String ? (arg['pin'] as String).trim() : '';
    final f0 = double.tryParse('$freq');
    final f = f0 == null ? null : (f0 * 1000).round() / 1000;
    if (f == null || f < 1.0 || f > 999.999) return {'error': 'Frequency 1.000-999.999 ke beech honi chahiye'};
    if (pin.length > 64) return {'error': 'PIN bahut lamba hai (max 64)'};
    _leave(c);
    final room = 'freq-${f.toStringAsFixed(3)}${pin.isEmpty ? '' : '#$pin'}';
    final members = _rooms.putIfAbsent(room, () => <String>{});
    final peers = members.toList();
    members.add(c.id);
    c.room = room;
    for (final id in peers) {
      _clients[id]?.emit('peer-joined', c.id);
    }
    return {
      'freq': f.toStringAsFixed(3),
      'private': pin.isNotEmpty,
      'peers': peers,
      'count': peers.length + 1,
      'speaker': _speakers[room],
    };
  }

  void _leave(_Client c) {
    final room = c.room;
    if (room == null) return;
    c.room = null;
    if (_speakers[room] == c.id) {
      _speakers.remove(room);
      _toRoom(room, 'speaker', null);
    }
    final members = _rooms[room];
    members?.remove(c.id);
    if (members != null && members.isEmpty) _rooms.remove(room);
    _toRoom(room, 'peer-left', c.id);
  }

  void _toRoom(String room, String event, Object? arg) {
    for (final id in _rooms[room] ?? const <String>{}) {
      _clients[id]?.emit(event, arg);
    }
  }
}

/// Is phone ke LAN IPv4 address (hotspot / Wi-Fi), doosre phone inme se kisi par judenge.
Future<List<String>> localAddresses() async {
  final out = <String>[];
  try {
    for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
      for (final a in i.addresses) {
        if (!a.isLoopback) out.add(a.address);
      }
    }
  } catch (_) {}
  return out;
}

/// Same Wi-Fi / hotspot par chal rahe offline server ko dhoondta hai. Mile to "http://ip:port" deta hai.
Future<String?> discoverLanServer({Duration timeout = const Duration(seconds: 3)}) async {
  final sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
  sock.broadcastEnabled = true;
  final done = Completer<String?>();
  sock.listen((e) {
    if (e != RawSocketEvent.read) return;
    final d = sock.receive();
    if (d == null) return;
    final msg = utf8.decode(d.data, allowMalformed: true);
    if (msg.startsWith(_reply) && !done.isCompleted) {
      done.complete('http://${d.address.address}:${msg.substring(_reply.length)}');
    }
  });
  // Global broadcast ke saath har interface ka /24 broadcast aur gateway (.1) bhi try karo,
  // kyunki kuch phones 255.255.255.255 wala packet nahi bhejte
  final targets = <String>{'255.255.255.255'};
  for (final a in await localAddresses()) {
    final p = a.split('.');
    if (p.length == 4) {
      targets.add('${p[0]}.${p[1]}.${p[2]}.255');
      targets.add('${p[0]}.${p[1]}.${p[2]}.1');
    }
  }
  final payload = utf8.encode(_probe);
  for (var round = 0; round < 3 && !done.isCompleted; round++) {
    for (final t in targets) {
      try {
        sock.send(payload, InternetAddress(t), discoveryPort);
      } catch (_) {}
    }
    await Future.any([done.future, Future.delayed(timeout ~/ 3)]);
  }
  sock.close();
  return done.isCompleted ? done.future : null;
}
