// Standalone Dart-Code adapter. The control file contains no source or commands.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

typedef Msg = Map<String, dynamic>;
const stopId = 'lsp-nap:shutdown';
const connectId = 'lsp-nap:connect';

Stream<Msg> frames(Stream<List<int>> input) async* {
  final header = <int>[];
  Uint8List? body;
  int used = 0;
  await for (final chunk in input) {
    int i = 0;
    while (i < chunk.length) {
      if (body == null) {
        header.add(chunk[i++]);
        if (header.length > 8192) throw FormatException('Long header');
        if (header.last != 10 ||
            header.length < 4 ||
            header[header.length - 2] != 13 ||
            header[header.length - 3] != 10 ||
            header[header.length - 4] != 13)
          continue;
        final length = RegExp(
          r'^Content-Length: *(\d+)\r?$',
          caseSensitive: false,
          multiLine: true,
        ).firstMatch(ascii.decode(header))?.group(1);
        final n = int.tryParse(length ?? '');
        if (n == null || n < 1 || n > 128 * 1024 * 1024)
          throw FormatException('Invalid frame size');
        body = Uint8List(n);
        header.clear();
        used = 0;
      }
      final count = (chunk.length - i).clamp(0, body.length - used);
      body.setRange(used, used + count, chunk, i);
      i += count;
      used += count;
      if (used == body.length) {
        yield jsonDecode(utf8.decode(body)) as Msg;
        body = null;
      }
    }
  }
  if (body != null || header.isNotEmpty) throw FormatException('Partial frame');
}

void send(IOSink sink, Msg msg) {
  final bytes = utf8.encode(jsonEncode(msg));
  sink.add(ascii.encode('Content-Length: ${bytes.length}\r\n\r\n'));
  sink.add(bytes);
}

Msg rpc(String method, [Object? id, Object? params]) => {
  'jsonrpc': '2.0',
  'method': method,
  if (id != null) 'id': id,
  if (params != null) 'params': params,
};

// LSP uses UTF-16 offsets by default, as do Dart strings.
int offset(String text, Msg pos) {
  int start = 0;
  for (int n = 0; n < pos['line']; n++) {
    start = text.indexOf('\n', start) + 1;
    if (start == 0) throw RangeError('Invalid line');
  }
  final end = text.indexOf('\n', start);
  final index = start + (pos['character'] as int);
  if (index < start || index > (end < 0 ? text.length : end))
    throw RangeError('Invalid column');
  return index;
}

class Snapshot {
  Msg? init, config, dtd;
  final docs = <String, Msg>{};
  final skipped = <String>{};
  bool supported = true;
  int size = 0;
  bool get ready => supported && skipped.isEmpty && init != null;
  void observe(Msg msg) {
    final p = msg['params'];
    switch (msg['method']) {
      case 'initialize':
        init = msg;
      case 'dart/connectToDtd':
        dtd = msg;
      case 'workspace/didChangeConfiguration':
        config = msg;
      case 'workspace/didChangeWorkspaceFolders':
      case 'notebookDocument/didOpen':
        // A changed root set requires fresh initialization by the editor.
        supported = false;
      case 'textDocument/didOpen':
      case 'textDocument/didClose':
      case 'textDocument/didChange':
        final doc = p['textDocument'] as Msg;
        final uri = doc['uri'] as String;
        final prev = docs.remove(uri);
        size -= (prev?['text'] as String?)?.length ?? 0;
        skipped.remove(uri);
        if (msg['method'] == 'textDocument/didClose') return;
        try {
          String text;
          if (msg['method'] == 'textDocument/didOpen') {
            text = doc['text'];
          } else {
            text = prev!['text'];
            for (final edit in p['contentChanges']) {
              final range = edit['range'];
              text = range == null
                  ? edit['text']
                  : text.replaceRange(
                      offset(text, range['start']),
                      offset(text, range['end']),
                      edit['text'],
                    );
            }
          }
          if (text.length + size > 4 * 1024 * 1024 ||
              docs.length >= 256 ||
              text.contains(RegExp(r'\r(?!\n)'))) {
            skipped.add(uri);
            return;
          }
          docs[uri] = {...?prev, ...doc, 'text': text};
          size += text.length;
        } catch (_) {
          skipped.add(uri);
        }
    }
  }
}

enum Phase { running, stopping, asleep, restoring, closing }

// Dart can leave its optional Fix All suggestion open indefinitely. Only
// this specific informational prompt can be dismissed on idle. A fresh
// editor ID keeps a late click from answering a new server's reused ID.
class FixPrompts {
  static const prefix = 'lsp-nap:fix:';
  static const message =
      'Your project contains issues that can be fixed automatically.';
  final pending = <String, ({Object serverId, int since})>{};
  int serial = 0;

  bool forward(Msg request, int now) {
    final params = request['params'];
    if (request['method'] != 'window/showMessageRequest' ||
        params is! Map ||
        params['type'] != 3 ||
        params['message'] != message)
      return false;
    final editorId = '$prefix${++serial}';
    pending[editorId] = (serverId: request['id'] as Object, since: now);
    request['id'] = editorId;
    return true;
  }

  void translateCancel(Msg notification) {
    final params = notification['params'];
    for (final entry in pending.entries) {
      if (entry.value.serverId == params['id']) {
        params['id'] = entry.key;
        return;
      }
    }
  }

  bool canDismiss(int now) =>
      pending.values.every((p) => now - p.since >= 30000);

  void dismiss(void Function(Msg) toEditor, void Function(Msg) toServer) {
    for (final entry in pending.entries) {
      toEditor(rpc(r'$/cancelRequest', null, {'id': entry.key}));
      toServer({'jsonrpc': '2.0', 'id': entry.value.serverId, 'result': null});
    }
    pending.clear();
  }
}

class Bridge {
  final fixes = FixPrompts();
  final List<String> args;
  Bridge(this.args);
  final snapshot = Snapshot();
  final requests = <Object>{}, callbacks = <Object>{}, progress = <Object>{};
  final queue = <Msg>[];
  // Older SDKs may answer before the initial analysis context is ready.
  // Only retry read-only requests for the same version of the document.
  final reads = <Object, Msg>{};
  int readyUntil = 0;
  void clearReads(String? uri) {
    reads.removeWhere(
      (_, m) => uri == null || m['params']?['textDocument']?['uri'] == uri,
    );
  }

  void report(String state) {
    final path = lease?.path;
    if (path == null) return;
    try {
      File('$path.status').writeAsStringSync(
        jsonEncode({
          'state': state,
          'sdk': Platform.version.split(' ').first,
          'adapter': pid,
          'server': child?.pid,
          'at': now,
        }),
      );
    } on FileSystemException {
      // Status is optional. A read-only directory must not block analysis.
    }
  }

  final registrations = <String, String>{}, aliases = <String, String>{};
  final diagnosed = <String>{};
  File? lease;
  Process? child;
  Phase phase = Phase.running;
  bool initialized = false;
  int lastActive = 0;
  int nextAttempt = 0;
  Timer? deadline;
  int get now => DateTime.now().millisecondsSinceEpoch;
  bool get idle {
    final stamp = lease?.statSync();
    if (stamp == null || stamp.type != FileSystemEntityType.file) return false;
    final age = now - stamp.modified.millisecondsSinceEpoch;
    return age >= 0 && age < 45000 && now - lastActive >= 3000;
  }

  void log(String event) {
    if (Platform.environment['LSP_NAP_TRACE'] == '1')
      stderr.writeln('lsp-nap: $event');
  }

  void fatal(Object error) {
    stderr.writeln('LSP Nap: connection ended (${error.runtimeType}).');
    child?.kill();
    exit(1);
  }

  Future<void> spawn() async {
    final p = await Process.start(Platform.resolvedExecutable, [
      ...Platform.executableArguments,
      'language-server',
      for (final arg in args)
        if (arg == '--lsp')
          '--protocol=lsp'
        else if (arg.startsWith('--port='))
          arg.replaceFirst('--port=', '--diagnostic-port=')
        else
          arg,
    ]);
    child = p;
    log('started ${p.pid}');
    p.stderr.listen(stderr.add);
    p.stdin.done.catchError((Object e) {
      if (child == p && phase != Phase.closing && phase != Phase.stopping)
        fatal(e);
    });
    frames(p.stdout).listen(
      server,
      onError: fatal,
      onDone: () async {
        final code = await p.exitCode;
        if (child != p) return;
        child = null;
        deadline?.cancel();
        log('exited ${p.pid} $code');
        if (phase != Phase.stopping || code != 0)
          exit(code == 0 && phase != Phase.closing ? 1 : code);
        phase = Phase.asleep;
        report('asleep');
        log('idle adapter RSS ${ProcessInfo.currentRss}');
        for (final uri in diagnosed) {
          send(
            stdout,
            rpc('textDocument/publishDiagnostics', null, {
              'uri': uri,
              'diagnostics': [],
            }),
          );
        }
        diagnosed.clear();
        tick();
      },
    );
    if (phase == Phase.restoring) send(p.stdin, snapshot.init!);
  }

  void tick() {
    if (phase == Phase.running &&
        now >= nextAttempt &&
        initialized &&
        snapshot.ready &&
        requests.isEmpty &&
        callbacks.isEmpty &&
        progress.isEmpty &&
        idle &&
        fixes.canDismiss(now)) {
      fixes.dismiss((m) => send(stdout, m), (m) => send(child!.stdin, m));
      phase = Phase.stopping;
      send(child!.stdin, rpc('shutdown', stopId));
      deadline = Timer(
        Duration(seconds: 10),
        () => fatal(TimeoutException('shutdown')),
      );
    } else if (phase == Phase.asleep && (queue.isNotEmpty || !idle)) {
      phase = Phase.restoring;
      report('restoring');
      deadline = Timer(
        Duration(seconds: 30),
        () => fatal(TimeoutException('initialize')),
      );
      spawn().catchError(fatal);
    }
  }

  void client(Msg m) {
    final method = m['method'];
    final id = m['id'];
    if (method == 'exit' && child == null) exit(0);
    if (method == 'shutdown' || method == 'exit') report('closed');
    if (phase == Phase.asleep && method == 'shutdown') {
      phase = Phase.closing;
      send(stdout, {'jsonrpc': '2.0', 'id': id, 'result': null});
      return;
    }
    if (method == null && id is String && id.startsWith(FixPrompts.prefix)) {
      final prompt = fixes.pending.remove(id);
      if (prompt != null) {
        send(child!.stdin, {...m, 'id': prompt.serverId});
      }
      return;
    }
    // Server requests during restore must be answered before initialization completes.
    if (method == null && callbacks.remove(id)) {
      send(child!.stdin, m);
      return;
    }
    if (phase == Phase.stopping ||
        phase == Phase.restoring ||
        phase == Phase.asleep) {
      if (method == 'workspace/didChangeWatchedFiles' &&
          phase != Phase.restoring)
        return;
      if (method == r'$/cancelRequest' && queue.isEmpty) return;
      queue.add(m);
      if (queue.length > 4096) fatal(StateError('Queue full'));
      tick();
      return;
    }
    if (method == 'initialize') {
      final pid = m['params']['processId'];
      if (pid is int && pid > 0)
        lease = File.fromUri(Platform.script.resolve('$pid.idle'));
    }
    if (method == 'initialized') {
      initialized = true;
      readyUntil = now + 5000;
      report('running');
    }
    if (method == 'textDocument/didChange' ||
        method == 'textDocument/didClose') {
      clearReads(m['params']['textDocument']['uri']);
    }
    if (method == r'$/cancelRequest') reads.remove(m['params']['id']);
    if (id != null &&
        now < readyUntil &&
        const {
          'textDocument/hover',
          'textDocument/definition',
          'textDocument/completion',
        }.contains(method)) {
      reads[id] = m;
    }
    if (method == 'shutdown' || method == 'exit') clearReads(null);
    if (method == 'shutdown' || method == 'exit') phase = Phase.closing;
    if (method != null && id != null) requests.add(id);
    if (method != null && method != 'workspace/didChangeWatchedFiles')
      lastActive = now;
    snapshot.observe(m);
    send(child!.stdin, m);
  }

  // Registrations belong to the still-connected editor. Reuse identical ones
  // across server generations, even when the SDK selects fresh IDs.
  bool registration(Msg m) {
    final p = m['params'];
    if (m['method'] == 'client/registerCapability') {
      final fresh = <Msg>[];
      for (final item in p['registrations']) {
        final key = jsonEncode([item['method'], item['registerOptions']]);
        final id = item['id'] as String;
        if (registrations.containsKey(key)) {
          aliases[id] = registrations[key]!;
        } else {
          registrations[key] = id;
          fresh.add(item);
        }
      }
      if (fresh.isEmpty) {
        send(child!.stdin, {'jsonrpc': '2.0', 'id': m['id'], 'result': null});
        return true;
      }
      p['registrations'] = fresh;
    } else if (m['method'] == 'client/unregisterCapability') {
      for (final item in p['unregisterations']) {
        item['id'] = aliases.remove(item['id']) ?? item['id'];
        registrations.removeWhere((k, v) => v == item['id']);
      }
    }
    return false;
  }

  void server(Msg m) {
    final method = m['method'];
    final id = m['id'];
    if (method == null) {
      if (id == stopId && phase == Phase.stopping) {
        if (m.containsKey('error')) fatal(StateError('Shutdown rejected'));
        send(child!.stdin, rpc('exit'));
        return;
      }
      if (id == connectId) return;
      if (phase == Phase.restoring && id == snapshot.init!['id']) {
        if (m.containsKey('error')) fatal(StateError('Initialize rejected'));
        deadline?.cancel();
        final sink = child!.stdin;
        aliases.clear();
        send(sink, rpc('initialized', null, {}));
        if (snapshot.config != null) send(sink, snapshot.config!);
        if (snapshot.dtd != null)
          send(sink, {...snapshot.dtd!, 'id': connectId});
        for (final doc in snapshot.docs.values) {
          send(sink, rpc('textDocument/didOpen', null, {'textDocument': doc}));
        }
        phase = Phase.running;
        lastActive = now;
        readyUntil = now + 5000;
        report('restored');
        // Background feature requests should not create rapid stop/start loops.
        nextAttempt = now + 60000;
        log('restored');
        for (final msg in queue) {
          client(msg);
        }
        queue.clear();
        return;
      }
      final original = reads[id];
      if (m['error']?['code'] == -32007 &&
          original != null &&
          now < readyUntil) {
        Timer(const Duration(milliseconds: 120), () {
          if (phase == Phase.running && identical(reads[id], original)) {
            send(child!.stdin, original);
          } else {
            requests.remove(id);
            send(stdout, m);
          }
        });
        return;
      }
      reads.remove(id);
      requests.remove(id);
      if (id == snapshot.init?['id'] && !initialized) {
        final encoding = m['result']?['capabilities']?['positionEncoding'];
        if (encoding != null && encoding != 'utf-16')
          snapshot.supported = false;
      }
    } else if (id != null) {
      if (registration(m)) return;
      if (!fixes.forward(m, now)) callbacks.add(id);
    } else if (method == r'$/cancelRequest') {
      fixes.translateCancel(m);
    } else if (method == r'$/progress') {
      final token = m['params']['token'];
      final value = m['params']['value'];
      if (value is Map && value['kind'] == 'begin') progress.add(token);
      if (value is Map && value['kind'] == 'end') progress.remove(token);
    } else if (method == 'textDocument/publishDiagnostics') {
      final uri = m['params']['uri'] as String;
      if (m['params']['diagnostics'].isEmpty) {
        diagnosed.remove(uri);
      } else {
        diagnosed.add(uri);
      }
    }
    send(stdout, m);
  }

  Future<void> run() async {
    await spawn();
    Timer.periodic(Duration(seconds: 1), (_) => tick());
    frames(stdin).listen(
      client,
      onError: fatal,
      onDone: () {
        if (phase != Phase.closing) child?.kill();
        Timer(Duration(seconds: 3), () {
          child?.kill();
          exit(0);
        });
      },
    );
  }
}

Future<void> main(List<String> args) async {
  final bridge = Bridge(args);
  await runZonedGuarded(bridge.run, (e, _) => bridge.fatal(e));
}
