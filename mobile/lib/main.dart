import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:io' show HttpClient, SocketException;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:socket_io_client/socket_io_client.dart' as io;

import 'lan_server.dart';
import 'updater.dart';

// Optional build-time default (--dart-define=SERVER_URL=...); app ke "Server URL" field se badla ja sakta hai
const defaultServerUrl = String.fromEnvironment('SERVER_URL');
// Frequency 3 decimal tak (1 unit = 0.001 MHz)
const minFreq = 1000, maxFreq = 999999;
// Native side (MainActivity): volume / headset / Bluetooth button se PTT
const pttChannel = MethodChannel('walkie/ptt');

void main() {
  FlutterForegroundTask.initCommunicationPort();
  runApp(const MaterialApp(
    debugShowCheckedModeBanner: false,
    home: WithForegroundTask(child: WalkieScreen()),
  ));
}

class WalkieScreen extends StatefulWidget {
  const WalkieScreen({super.key});
  @override
  State<WalkieScreen> createState() => _WalkieScreenState();
}

class _WalkieScreenState extends State<WalkieScreen> with WidgetsBindingObserver {
  io.Socket? _socket;
  String? _url;
  Timer? _retry;
  bool _wantJoin = false;
  io.Socket get socket => _socket!;
  final urlCtrl = TextEditingController(text: defaultServerUrl);
  final pinCtrl = TextEditingController();
  final lan = LanServer();
  String? lanInfo; // offline host ka address, doosre phone ise daalenge
  bool hwPtt = true; // volume / headset button se bolna
  bool _pttHeld = false; // button abhi daba hai ya nahi (server ack aane tak)
  MediaStream? stream;
  final Map<String, RTCPeerConnection> pcs = {};
  final Map<String, List<RTCIceCandidate>> pendingIce = {};
  int freq = 146500;
  bool joined = false, talking = false;
  String status = 'Not connected';
  int count = 0;

  static const cfg = {
    'iceServers': [
      {'urls': 'stun:stun.l.google.com:19302'}
    ]
  };

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => checkForUpdate(context));
    _initForegroundService();
    pttChannel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'down':
          _pttDown();
        case 'up':
          _pttUp();
        case 'toggle': // Bluetooth / headset button: ek baar dabao = shuru, dobara = band
          _pttHeld || talking ? _pttUp() : _pttDown();
      }
    });
    SharedPreferences.getInstance().then((p) {
      hwPtt = p.getBool('hw_ptt') ?? true;
      pinCtrl.text = p.getString('pin') ?? '';
      final u = p.getString('server_url');
      if (u != null) urlCtrl.text = u;
      // Free servers sleep when idle; connecting early wakes them up
      final url = _normalizeUrl(urlCtrl.text);
      if (mounted && url.isNotEmpty) _connect(url);
    });
  }

  bool _validUrl(String u) => u.startsWith('http://') || u.startsWith('https://');

  // Accepts "name.onrender.com" too; trailing slashes are dropped
  String _normalizeUrl(String u) {
    u = u.trim().replaceAll(RegExp(r'/+$'), '');
    if (u.isNotEmpty && !_validUrl(u)) u = 'https://$u';
    return u;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      checkForUpdate(context);
      final s = _socket;
      if (s != null && !s.connected) s.connect();
    }
  }

  bool _probing = false;

  // A plain HTTP request tells apart "no server at this URL" from "server asleep" from "WebSocket blocked"
  Future<void> _explainFailure(String url, Object? err) async {
    if (_probing) return;
    _probing = true;
    var msg = '';
    try {
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
      try {
        final req = await client.getUrl(Uri.parse('$url/socket.io/?EIO=4&transport=polling'));
        final res = await req.close().timeout(const Duration(seconds: 70));
        final body = await res.transform(utf8.decoder).join();
        if (res.statusCode == 404) {
          msg = 'Is URL pe walkie server nahi mila (404).\nRender pe server deploy karein ya sahi Server URL daalein.';
        } else if (res.statusCode == 200 && body.contains('"sid"')) {
          msg = 'Server chal raha hai par WebSocket connect nahi hua:\n$err';
        } else {
          msg = 'Server ne error diya (${res.statusCode}), jag raha ho sakta hai, 1 min ruko...';
        }
      } finally {
        client.close(force: true);
      }
    } on TimeoutException {
      msg = 'Server jawab nahi de raha (so raha hoga), 1 min ruko...';
    } on SocketException {
      msg = 'Server tak pahunch nahi paye. Internet ya Server URL check karein.';
    } catch (e) {
      msg = 'Connect error: $e';
    }
    _probing = false;
    if (mounted && _url == url && !(_socket?.connected ?? false)) setState(() => status = msg);
  }

  void _closeSocket() {
    _retry?.cancel();
    _socket?.clearListeners();
    _socket?.dispose();
  }

  void _connect(String url) {
    _closeSocket();
    final sock = io.io(url, io.OptionBuilder().setTransports(['websocket']).disableAutoConnect().build());
    _socket = sock;
    _url = url;
    sock.on('connect', (_) {
      if (_wantJoin) {
        _emitJoin();
      } else if (mounted) {
        setState(() => status = 'Server connected');
      }
    });
    sock.on('disconnect', (_) {
      if (!mounted) return;
      _pttHeld = false;
      _syncHwPtt(false);
      stream?.getAudioTracks().first.enabled = false; // connection toota to mic band
      setState(() {
        joined = false;
        talking = false;
        status = 'Server se connection toot gaya, dobara try ho raha hai...';
      });
    });
    sock.on('connect_error', (e) {
      if (!mounted) return;
      setState(() => status = 'Server se connect ho raha hai...');
      _explainFailure(url, e);
    });
    sock.on('signal', (d) => _onSignal(d['from'], d['data']));
    sock.on('peer-left', (id) {
      _dropPeer(id);
      if (mounted) setState(() => count = count > 1 ? count - 1 : 1);
    });
    sock.on('peer-joined', (_) {
      if (mounted) setState(() => count++);
    });
    sock.on('speaker', (id) {
      if (!mounted) return;
      setState(() {
          status = id == null
              ? 'Channel free'
              : id == sock.id
                  ? 'You are talking...'
                  : 'Someone is talking...';
      });
    });
    // Initial connection can fail while the server is waking up, so keep retrying
    _retry = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!sock.connected) sock.connect();
    });
    sock.connect();
  }

  // Foreground service keeps mic + socket alive when the app is in background
  void _initForegroundService() {
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'walkie_service',
        channelName: 'Walkie Talkie',
        channelImportance: NotificationChannelImportance.LOW,
      ),
      iosNotificationOptions: const IOSNotificationOptions(),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.nothing(),
        allowWakeLock: true,
        allowWifiLock: true,
      ),
    );
  }

  Future<void> _startService(String freqText) async {
    await FlutterForegroundTask.requestNotificationPermission();
    final title = 'Walkie Talkie';
    final text = 'Listening on $freqText MHz';
    if (await FlutterForegroundTask.isRunningService) {
      await FlutterForegroundTask.updateService(notificationTitle: title, notificationText: text);
    } else {
      await FlutterForegroundTask.startService(
        serviceId: 256,
        notificationTitle: title,
        notificationText: text,
        serviceTypes: [ForegroundServiceTypes.microphone],
      );
    }
  }

  Future<void> _ensureMic() async {
    if (stream != null) return;
    await Permission.microphone.request();
    stream = await navigator.mediaDevices.getUserMedia({'audio': true, 'video': false});
    stream!.getAudioTracks().first.enabled = false;
    await Helper.setSpeakerphoneOn(true);
  }

  Future<RTCPeerConnection> _peer(String id) async {
    if (pcs[id] != null) return pcs[id]!;
    final pc = await createPeerConnection(cfg);
    pcs[id] = pc;
    for (final t in stream!.getAudioTracks()) {
      await pc.addTrack(t, stream!);
    }
    pc.onIceCandidate = (c) => socket.emit('signal', {
          'to': id,
          'data': {'candidate': c.toMap()}
        });
    return pc; // incoming audio plays automatically via native WebRTC
  }

  void _dropPeer(String id) {
    pcs.remove(id)?.close();
    pendingIce.remove(id);
  }

  Future<void> _onSignal(String from, Map data) async {
    final pc = await _peer(from);
    if (data['sdp'] != null) {
      final s = data['sdp'];
      await pc.setRemoteDescription(RTCSessionDescription(s['sdp'], s['type']));
      for (final c in pendingIce.remove(from) ?? []) {
        await pc.addCandidate(c);
      }
      if (s['type'] == 'offer') {
        final answer = await pc.createAnswer();
        await pc.setLocalDescription(answer);
        socket.emit('signal', {'to': from, 'data': {'sdp': answer.toMap()}});
      }
    } else if (data['candidate'] != null) {
      final c = data['candidate'];
      final cand = RTCIceCandidate(c['candidate'], c['sdpMid'], c['sdpMLineIndex']);
      if (await pc.getRemoteDescription() == null) {
        (pendingIce[from] ??= []).add(cand);
      } else {
        await pc.addCandidate(cand);
      }
    }
  }

  Future<void> _join() async {
    final url = _normalizeUrl(urlCtrl.text);
    if (url.isEmpty) {
      setState(() => status = 'Pehle Server URL daalein');
      return;
    }
    urlCtrl.text = url;
    try {
      await _ensureMic();
    } catch (_) {
      setState(() => status = 'Microphone permission chahiye (Settings mein allow karein)');
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('pin', pinCtrl.text.trim());
    // Only remember a custom URL, so a new built-in default reaches users after an update
    if (url == defaultServerUrl || _isLocalHost(url)) {
      await prefs.remove('server_url');
    } else {
      await prefs.setString('server_url', url);
    }
    _wantJoin = true;
    if (_socket == null || _url != url) _connect(url);
    if (socket.connected) {
      _emitJoin();
    } else {
      setState(() => status = 'Server se connect ho raha hai... (pehli baar 1 min lag sakta hai)');
    }
  }

  void _emitJoin() {
    pcs.keys.toList().forEach(_dropPeer);
    socket.emitWithAck('join', {'freq': _freqText, 'pin': pinCtrl.text.trim()}, ack: (res) async {
      if (!mounted) return;
      if (res['error'] != null) {
        _wantJoin = false;
        setState(() => status = res['error']);
        return;
      }
      _startService(res['freq']);
      setState(() {
        joined = true;
        count = res['count'];
        status = 'Joined ${res['freq']} MHz${res['private'] == true ? ' (private)' : ''}'
            '${res['speaker'] != null ? ' - Someone is talking...' : ''}';
      });
      _syncHwPtt(true);
      for (final id in List<String>.from(res['peers'])) {
        final pc = await _peer(id);
        final offer = await pc.createOffer();
        await pc.setLocalDescription(offer);
        socket.emit('signal', {'to': id, 'data': {'sdp': offer.toMap()}});
      }
    });
  }

  void _pttDown() {
    if (!joined || talking || _pttHeld) return;
    _pttHeld = true;
    socket.emitWithAck('ptt-start', null, ack: (ok) {
      if (!mounted) return;
      if (ok != true) {
        _pttHeld = false;
        setState(() => status = 'Channel busy');
        return;
      }
      // Button ack aane se pehle chhod diya gaya: channel turant chhod do
      if (!_pttHeld) {
        socket.emit('ptt-stop');
        return;
      }
      stream!.getAudioTracks().first.enabled = true;
      setState(() => talking = true);
    });
  }

  void _pttUp() {
    _pttHeld = false;
    if (!talking) return;
    stream!.getAudioTracks().first.enabled = false;
    socket.emit('ptt-stop');
    setState(() => talking = false);
  }

  bool _isLocalHost(String url) => url.contains('://127.0.0.1:');

  // Joined hone par hi volume button PTT banta hai, warna volume normal kaam kare
  void _syncHwPtt(bool on) {
    pttChannel.invokeMethod('setEnabled', on && hwPtt).catchError((_) {});
  }

  // Offline host: isi phone par server chalao (hotspot ya same Wi-Fi par doosre phone judenge)
  Future<void> _toggleHost() async {
    if (lan.running) {
      await lan.stop();
      pttChannel.invokeMethod('lanLock', false).catchError((_) {});
      setState(() {
        lanInfo = null;
        status = 'Offline host band';
      });
      return;
    }
    try {
      await lan.start();
    } catch (e) {
      setState(() => status = 'Offline server start nahi hua: $e');
      return;
    }
    pttChannel.invokeMethod('lanLock', true).catchError((_) {});
    final ips = await localAddresses();
    urlCtrl.text = 'http://127.0.0.1:$lanPort';
    setState(() {
      lanInfo = ips.isEmpty
          ? 'Pehle hotspot ya Wi-Fi on karein'
          : 'Offline host chalu. Doosre phone isi hotspot/Wi-Fi se judkar "Offline join" dabayein '
              'ya ye URL daalein:\n${ips.map((ip) => 'http://$ip:$lanPort').join('\n')}';
    });
    await _join();
  }

  // Offline join: same Wi-Fi / hotspot par host phone dhoondo
  Future<void> _findHost() async {
    setState(() => status = 'Offline host dhoond rahe hain...');
    final url = await discoverLanServer();
    if (!mounted) return;
    if (url == null) {
      setState(() => status = 'Koi offline host nahi mila. Host ke hotspot/Wi-Fi se judein, '
          'ya host par dikh raha URL "Server URL" mein daalein.');
      return;
    }
    urlCtrl.text = url;
    await _join();
  }

  void _step(int d) => setState(() {
        freq = (freq + d).clamp(minFreq, maxFreq).toInt();
      });

  String get _freqText => (freq / 1000).toStringAsFixed(3);

  Future<void> _editFreq() async {
    final c = TextEditingController(text: _freqText);
    final v = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Frequency (MHz)'),
        content: TextField(
          controller: c,
          autofocus: true,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: const InputDecoration(hintText: '1.000 - 999.999'),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx, c.text), child: const Text('OK'))],
      ),
    );
    final parsed = double.tryParse(v ?? '');
    if (parsed != null) setState(() => freq = (parsed * 1000).round().clamp(minFreq, maxFreq).toInt());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _closeSocket();
    lan.stop();
    pcs.keys.toList().forEach(_dropPeer);
    stream?.dispose();
    FlutterForegroundTask.stopService();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF111111),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
            Container(
              width: 300,
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(color: const Color(0xFF8FD18F), borderRadius: BorderRadius.circular(8)),
              child: Column(children: [
                const Text('FREQ (MHz) 1.000 - 999.999', style: TextStyle(color: Color(0xFF005522))),
                GestureDetector(
                  onTap: _editFreq,
                  child: Text(_freqText,
                      style: const TextStyle(fontSize: 48, fontWeight: FontWeight.bold, color: Color(0xFF005522))),
                ),
                Text(joined ? '$count on this frequency' : 'Not connected',
                    style: const TextStyle(color: Color(0xFF005522))),
              ]),
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: 300,
              child: TextField(
                controller: urlCtrl,
                style: const TextStyle(color: Colors.white),
                decoration: const InputDecoration(
                    labelText: 'Server URL',
                    hintText: 'https://your-server.onrender.com',
                    labelStyle: TextStyle(color: Colors.white70),
                    hintStyle: TextStyle(color: Colors.white24),
                    isDense: true),
              ),
            ),
            SizedBox(
              width: 300,
              child: TextField(
                controller: pinCtrl,
                obscureText: true,
                style: const TextStyle(color: Colors.white),
                decoration: const InputDecoration(
                    labelText: 'PIN (optional) - private channel',
                    labelStyle: TextStyle(color: Colors.white70),
                    isDense: true),
              ),
            ),
            const SizedBox(height: 8),
            Wrap(alignment: WrapAlignment.center, spacing: 8, children: [
              OutlinedButton(
                onPressed: _toggleHost,
                child: Text(lan.running ? 'Offline host band karo' : 'Offline host',
                    style: const TextStyle(color: Colors.white)),
              ),
              OutlinedButton(
                onPressed: lan.running ? null : _findHost,
                child: const Text('Offline join', style: TextStyle(color: Colors.white)),
              ),
            ]),
            if (lanInfo != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 4),
                child: SelectableText(lanInfo!,
                    textAlign: TextAlign.center, style: const TextStyle(color: Colors.amberAccent, fontSize: 13)),
              ),
            const SizedBox(height: 4),
            Wrap(alignment: WrapAlignment.center, children: [
              for (final d in [-1000, -100, -1, 1, 100, 1000])
                TextButton(
                  onPressed: () => _step(d),
                  child: Text('${d < 0 ? '−' : '+'}${(d.abs() / 1000).toString().replaceFirst(RegExp(r'^0(?=\.)'), '')}',
                      style: const TextStyle(color: Colors.white, fontSize: 18)),
                ),
            ]),
            ElevatedButton(onPressed: _join, child: const Text('Join Frequency')),
            const SizedBox(height: 32),
            GestureDetector(
              onTapDown: (_) => _pttDown(),
              onTapUp: (_) => _pttUp(),
              onTapCancel: _pttUp,
              child: Container(
                width: 180,
                height: 180,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: !joined ? Colors.grey : talking ? Colors.green : Colors.red,
                  boxShadow: talking ? [const BoxShadow(color: Colors.green, blurRadius: 30)] : null,
                ),
                alignment: Alignment.center,
                child: const Text('HOLD TO TALK',
                    style: TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.bold)),
              ),
            ),
            const SizedBox(height: 20),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Text(status, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white)),
            ),
            SizedBox(
              width: 300,
              child: SwitchListTile(
                dense: true,
                value: hwPtt,
                onChanged: (v) async {
                  setState(() => hwPtt = v);
                  _syncHwPtt(joined);
                  (await SharedPreferences.getInstance()).setBool('hw_ptt', v);
                },
                title: const Text('Volume / headset button se bolo',
                    style: TextStyle(color: Colors.white70, fontSize: 14)),
              ),
            ),
            TextButton(
              onPressed: () => checkForUpdate(context, silent: false),
              child: Text('Check for update (build $buildNumber)', style: const TextStyle(color: Colors.white54)),
            ),
          ]),
          ),
        ),
      ),
    );
  }
}
