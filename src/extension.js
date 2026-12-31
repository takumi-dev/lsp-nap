'use strict';
const vscode = require('vscode');
const fs = require('node:fs');
const path = require('node:path');
const exec = require('node:util').promisify(require('node:child_process').execFile);
const { Clock, Gate, isTarget } = require('./policy');

let cleanup;
function activate(ctx) {
  if (!vscode.workspace.isTrusted || vscode.env.remoteName) return;
  const {window: win, workspace: ws, commands, debug, tasks} = vscode;
  const root = ctx.globalStorageUri.fsPath;
  const adapter = path.join(root, 'nap.dart');
  const kernel = path.join(root, 'nap.dill');
  const lease = path.join(root, process.pid + '.idle');
  const clock = new Clock(Date.now());
  function adapterStatus() {
    try {
      const status = JSON.parse(fs.readFileSync(lease + '.status', 'utf8'));
      if (status.at < activatedAt - 60000 || !['running','restoring','restored','asleep','closed'].includes(status.state)) return '';
      return ' | last adapter event: ' + status.state + ' at ' + new Date(status.at).toLocaleTimeString();
    } catch { return ''; }
  }
  const activatedAt = Date.now();
  const sessions = new Set();
  const output = win.createOutputChannel('LSP Nap');
  let pinned = false, timer, stopped = false, lastLease = 0;
  let rustStatus = 'off', dartStatus = 'not configured', lastError = '';
  const rust = new Gate(async sleep => {
    const id = 'rust-analyzer.' + (sleep ? 'stopServer' : 'startServer');
    if (!vscode.extensions.getExtension('rust-lang.rust-analyzer')?.isActive ||
        !(await commands.getCommands(true)).includes(id)) throw Error('Rust command unavailable');
    await commands.executeCommand(id);
    output.appendLine('Rust command completed: ' + id);
  });
  function leaseDart(sleep, now) {
    if (!sleep) {
      if (lastLease || fs.existsSync(lease)) fs.rmSync(lease, {force: true});
      lastLease = 0;
    } else if (!lastLease || now - lastLease >= 15000 || now < lastLease) {
      // Never write editor contents or workspace paths to the control file.
      if (!lastLease) fs.writeFileSync(lease, '', {mode: 0o600, flag: 'wx'});
      else fs.utimesSync(lease, new Date(now), new Date(now));
      lastLease = now;
    }
  }
  function update() {
    if (stopped) return;
    const now = Date.now();
    const cfg = ws.getConfiguration('lspNap');
    const state = {
      pinned, focused: win.state.focused, visible: win.visibleTextEditors.map(e => e.document),
      dirty: ws.textDocuments.filter(d => d.isDirty),
      busy: !!(debug.activeDebugSession || sessions.size || tasks.taskExecutions.length)
    };
    const evaluate = (lang, enabled) => clock.evaluate(lang, {...state, enabled}, now, cfg.get('idleMinutes'));
    const configured = [adapter, kernel].includes(ws.getConfiguration('dart').get('analyzerPath'));
    const dart = evaluate('dart', configured && cfg.get('dart'));
    dartStatus = configured ? (dart.sleep ? 'sleep requested' : dart.detail) : 'not configured';
    try {
      leaseDart(dart.sleep, now);
    } catch {
      lastLease = 0;
      dartStatus = 'control file unavailable';
    }
    const active = vscode.extensions.getExtension('rust-lang.rust-analyzer')?.isActive;
    const next = evaluate('rust', active && cfg.get('rust'));
    rustStatus = next.detail;
    void rust.set(next.sleep).then(() => {
      lastError = '';
    }, () => {
      if (!lastError) output.appendLine('Rust transition failed. Check rust-analyzer commands.');
      lastError = 'command failed';
    });
  }
  function refresh(doc) {
    if (doc) clock.touch(doc, Date.now());
    update();
  }
  function activity(d) {
    if (isTarget(d, 'dart') || isTarget(d, 'rust')) refresh(d);
  }
  async function prepare(compile) {
    const source = ctx.asAbsolutePath('src/nap.dart');
    const target = compile ? kernel : adapter;
    const temp = target + '.' + process.pid + '.tmp';
    try {
      fs.mkdirSync(root, {recursive: true, mode: 0o700});
      if (compile) {
        const selection = await win.showOpenDialog({
          title: 'Select the trusted Dart SDK executable used for all Dart workspaces (bin/dart)',
          openLabel: 'Compile with this Dart SDK', canSelectMany: false, canSelectFolders: false
        });
        if (!selection?.length) return;
        const bin = selection[0].fsPath;
        if (!/^dart(\.exe)?$/i.test(path.basename(bin))) {
          return win.showErrorMessage('Choose the Dart SDK binary named dart or dart.exe.');
        }
        await exec(bin, ['compile','kernel',source,'-o',temp], {cwd:root,timeout:120000});
      } else fs.copyFileSync(source, temp, fs.constants.COPYFILE_EXCL);
      fs.renameSync(temp, target);
      await vscode.env.clipboard.writeText(target);
      void win.showInformationMessage('Adapter path copied. Set Dart: Analyzer Path in User Settings, then restart the Dart analysis server. Clear that setting before uninstalling.');
    } catch {
      void win.showErrorMessage('Could not prepare adapter. Verify SDK and storage permissions. No settings changed.');
    } finally {
      try { fs.rmSync(temp,{force:true}); } catch { /* Best-effort cleanup. */ }
    }
  }
  ctx.subscriptions.push(output,
    commands.registerCommand('lspNap.restDart', () => {
      clock.last.dart = Date.now() - 1440 * 60000;
      update();
      void win.showInformationMessage('LSP Nap: Dart ' + dartStatus);
    }),
    commands.registerCommand('lspNap.setupDart', () => prepare(false)),
    commands.registerCommand('lspNap.prepareKernel', () => prepare(true)),
    commands.registerCommand('lspNap.toggle', () => {
      pinned = !pinned;
      update();
      void win.showInformationMessage(pinned ? 'LSP Nap: keeping servers awake' : 'LSP Nap: idle timer enabled');
    }),
    commands.registerCommand('lspNap.status', () => {
      update();
      output.appendLine('Dart: ' + dartStatus + adapterStatus() + ' | Rust: ' + (lastError || (rust.sleeping ? 'stop issued' : rustStatus)));
      output.show(true);
    }),
    win.onDidChangeWindowState(() => update()),
    win.onDidChangeVisibleTextEditors(() => update()),
    win.onDidChangeActiveTextEditor(e => refresh(e?.document)),
    ws.onDidOpenTextDocument(activity), ws.onDidCloseTextDocument(activity),
    ws.onDidChangeTextDocument(e => activity(e.document)), ws.onDidSaveTextDocument(activity),
    ws.onDidChangeConfiguration(() => update()),
    debug.onDidStartDebugSession(s => { sessions.add(s.id); update(); }),
    debug.onDidTerminateDebugSession(s => { sessions.delete(s.id); update(); }),
    tasks.onDidStartTask(() => update()), tasks.onDidEndTask(() => update())
  );
  update();
  timer = setInterval(update, 5000);
  cleanup = async () => {
    stopped = true;
    clearInterval(timer);
    try { leaseDart(false, Date.now()); } catch { /* The lease will expire. */ }
    await rust.set(false).catch(() => {});
  };
}
module.exports = {activate, deactivate: () => cleanup?.()};
