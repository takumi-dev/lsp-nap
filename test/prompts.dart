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

void main() {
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
