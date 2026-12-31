# LSP Nap

[日本語](README.ja.md) · Experimental · Local VS Code desktop

Switch from Dart to another language without closing your workspace. After 10 minutes with no visible Dart editor in the focused window, LSP Nap asks the Dart analysis server to shut down. Return to Dart and the adapter starts a new SDK server, restores documents and forwards pending requests. A separate opt-in adapter uses rust-analyzer's stop and start commands.

The editor and Dart tooling daemon stay open. You trade background diagnostics and some first-request latency for a smaller idle process tree. The adapter also adds overhead while awake. Measure the combined footprint on your own workload.

**Upgrading to 0.1.3** — Run the setup command again with the same SDK and restart the Dart analysis server. Earlier adapters could stay awake indefinitely while VS Code waited for an answer to Dart’s optional automatic fixes prompt. When all sleep conditions are met and that specific prompt has been open for at least 30 seconds, LSP Nap dismisses it without selecting an action. Late replies are ignored. Other prompts and active analysis still block sleep. Check **LSP Nap: Show Status** for `asleep` to confirm shutdown.

## Try it

1. In a **separate local VS Code profile**, install **LSP Nap** (`lsp-nap.lsp-nap`) from Extensions and open a trusted local folder in VS Code 1.95+. If building from source, run `npm run package` with Python 3.10+ and Node 22+, then use **Extensions: Install from VSIX** on the file under `dist/`.
2. Install Dart-Code and verify the default SDK works. Save your previous **Dart: Analyzer Path**. Do not combine this with another custom analyzer. This setting applies to *all* Dart projects using the profile.
3. Pick one setup command. Both copy a path to the clipboard. They do not change settings.
   - **LSP Nap: Compile Low-Memory Dart Adapter and Copy Path** for one fixed SDK. Choose the trusted SDK executable, e.g. `bin/cache/dart-sdk/bin/dart` inside Flutter. This executes the selected binary. Recompile after SDK changes.
   - **LSP Nap: Prepare Dart Adapter and Copy Path** for a source adapter with higher idle memory. Use a matching SDK for each kernel. For mixed SDKs, scope the compiled path to one local workspace in an ignored settings file.
4. Paste the path into **Dart: Analyzer Path** in User Settings. Reload the window. Repeat setup after adapter upgrades. Never commit this path.
5. Set the following in User Settings for a short trial. Open a Dart file, verify hover, save, then switch to a Markdown file so no Dart editor is visible. Wait about 70 seconds. Check **LSP Nap: Show Status** and the analyzer process in your OS monitor. Return to Dart and check hover and definition again.

```json
{
  "lspNap.idleMinutes": 1,
  "lspNap.dart": true,
  "lspNap.rust": false
}
```

**Rollback** — Restore or clear `dart.analyzerPath` and reload the window **before uninstalling**. The prepared adapter lives in VS Code global storage. Setting `lspNap.dart` to false wakes the analyzer but keeps the adapter in the path.

## Behavior and limits

- Default 10 minutes, range 1–1440. A visible target editor in a focused window, unsaved changes to that language, a VS Code task or a debug session prevents sleep. An unfocused window can sleep. Use **LSP Nap: Toggle Keep Awake for This Window** for long-running terminal work. Status reports the requested state and the last adapter event. Use **LSP Nap: Request Dart Sleep Now** to skip the idle timer while keeping safeguards.
- Dart-Code launches the adapter via [dart.analyzerPath](https://dartcode.org/docs/settings/#dartanalyzerpath). Idle control uses an empty, expiring per-host marker. The adjacent status file records the last transition, timestamp, SDK version and process IDs. Editor contents and requests stay in memory. The SDK and installed extensions retain their normal behavior. No process scanning or killing unrelated processes.
- The adapter waits for outstanding requests and progress, sends LSP shutdown and exit, and clears published diagnostics while asleep. It wakes on a new request or removal/expiry of the 45-second marker. Background calls can wake it too. A 60-second cooldown limits rapid cycles.
- Sleep is skipped for changed workspace roots, notebook sessions, unsupported position encodings or incomplete snapshots. Snapshot limit is 256 documents and 4,194,304 UTF-16 code units total. Messages over 128 MiB or more than 4,096 queued messages cause disconnection. Unusual dynamic registrations, plugins and Flutter tooling need more testing. If features fail, revert the path.
- Rust requires active **rust-lang.rust-analyzer** and `lspNap.rust` enabled. A manually stopped server may be restarted. Remote windows, other language servers and browser editions are outside this prototype.

## Verification

Run `npm test` with Dart 3.14.0 on PATH. Tests cover timers, safeguards, concurrent transitions and both adapters for Dart using the actual SDK over stdio. They simulate the editor, including a UTF-16 change that differs from the file on disk. The harness directly signals sleep to stress recovery even though the UI normally protects dirty files. Test output includes adapter-only RSS and latency to first hover on a tiny example. No full-project memory savings or end-to-end Flutter or Rust compatibility are claimed.

MIT. No third-party runtime packages are bundled.
