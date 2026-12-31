import 'dart:async';
import 'dart:io';

import '../src/nap.dart';

void check(bool value, String detail) {
  if (!value) throw StateError(detail);
}

Msg suggestion(Object id) => rpc('window/showMessageRequest', id, {
  'type': 3,
  'message': 'Your project contains issues that can be fixed automatically.',
  'actions': [
    {'title': 'Review'},
  ],
});

Future<void> main() async {
  await checkShutdownGate();
  final prompts = FixPrompts();
  for (final m in [
    rpc('workspace/applyEdit', 1, {}),
    rpc('window/showMessageRequest', 1, {
      'type': 3,
      'message': 'Choose a setting',
    }),
    rpc('window/showMessageRequest', 2, {
      'type': 2,
      'message': FixPrompts.message,
    }),
    rpc('window/showMessageRequest', 3, {
      'type': 1,
      'message': FixPrompts.message,
    }),
    rpc('window/showMessageRequest', 4, null),
  ]) {
    check(!prompts.forward(m, 0), 'unrelated request intercepted');
  }
  final a = suggestion(1), b = suggestion('2');
  check(prompts.forward(a, 1000) && prompts.forward(b, 2000), 'missing prompt');
  check(!prompts.canDismiss(0), 'clock rollback');
  check(!prompts.canDismiss(31999), 'youngest prompt is still protected');
  check(prompts.canDismiss(32000), 'timeout boundary');
  final cancel = rpc(r'$/cancelRequest', null, {'id': '2'});
  prompts.translateCancel(cancel);
  check(cancel['params']['id'] == b['id'], 'cancel ID');
  final editor = <Msg>[], server = <Msg>[];
  prompts.dismiss(editor.add, server.add);
  check(editor.length == 2 && server.length == 2, 'missing dismissal');
  check(
    editor.first['method'] == r'$/cancelRequest' &&
        editor.first['params']['id'] == a['id'],
    'editor cancel',
  );
  check(server.first['id'] == 1 && server.last['id'] == '2', 'server IDs');
  check(
    server.every((m) => m.containsKey('result') && m['result'] == null),
    'must not select actions',
  );
  final bridge = Bridge([]);
  final old = suggestion(1);
  bridge.fixes.forward(old, 0);
  bridge.fixes.dismiss(editor.add, server.add);
  bridge.phase = Phase.asleep;
  bridge.client({
    'id': old['id'],
    'result': {'title': 'Review'},
  });
  check(
    bridge.queue.isEmpty && bridge.phase == Phase.asleep,
    'late reply woke server',
  );
  final fresh = suggestion(1);
  bridge.fixes.forward(fresh, 100000);
  check(fresh['id'] != old['id'], 'reused editor ID');
  bridge.client({
    'id': old['id'],
    'error': {'code': -32800},
  });
  check(
    bridge.fixes.pending.length == 1,
    'late cancellation reached a new prompt',
  );
}

// Run the real bridge handlers with a controlled clock. The fake process
// records LSP frames, so a change to the shutdown gate fails this test even
// if a particular SDK no longer offers automatic fixes on tiny projects.
class RecordingServer implements Process {
  final input = StreamController<List<int>>();
  @override
  late final stdin = IOSink(input.sink);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class TestBridge extends Bridge {
  TestBridge() : super([]);
  @override
  int now = 100000;
  @override
  bool idle = false;
}

Future<void> checkShutdownGate() async {
  final server = RecordingServer();
  final input = frames(server.input.stream).toList();
  final bridge = TestBridge()
    ..child = server
    ..initialized = true;
  bridge.snapshot.init = rpc('initialize', 0, {});
  final first = suggestion(41);
  bridge.server(first);
  bridge.client({
    'id': first['id'],
    'result': {'title': 'Review'},
  });
  final second = suggestion(42);
  bridge.server(second);
  bridge.now += 29999;
  bridge.idle = true;
  bridge.tick();
  check(bridge.phase == Phase.running, 'premature shutdown');
  bridge.now++;
  bridge.idle = false;
  bridge.tick();
  check(bridge.fixes.pending.isNotEmpty, 'dismissed while active');
  bridge.idle = true;
  bridge.server(rpc('workspace/applyEdit', 43, {}));
  bridge.tick();
  check(bridge.phase == Phase.running, 'pending edit ignored');
  bridge.client({
    'id': 43,
    'result': {'applied': false},
  });
  bridge.progress.add('analysis');
  bridge.tick();
  check(bridge.phase == Phase.running, 'active analysis ignored');
  bridge.progress.clear();
  bridge.requests.add(44);
  bridge.tick();
  check(bridge.phase == Phase.running, 'pending request ignored');
  bridge.requests.clear();
  bridge.tick();
  bridge.deadline?.cancel();
  check(bridge.phase == Phase.stopping, 'unanswered suggestion blocked sleep');
  await server.stdin.close();
  final sent = await input;
  check(sent.length == 4, 'unexpected server traffic');
  check(
    sent[0]['id'] == 41 && sent[0]['result']['title'] == 'Review',
    'normal reply lost',
  );
  check(
    sent[1]['id'] == 43 && sent[1]['result']['applied'] == false,
    'edit reply lost',
  );
  check(
    sent[2]['id'] == 42 &&
        sent[2].containsKey('result') &&
        sent[2]['result'] == null,
    'missing no-selection reply',
  );
  check(sent[3]['method'] == 'shutdown', 'shutdown must follow dismissal');
}
