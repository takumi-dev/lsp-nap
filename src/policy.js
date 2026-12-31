'use strict';

function isTarget(document, lang) {
  if (!document) return false;
  if (document.languageId === lang) return true;
  const name = document.fileName?.split(/[\\/]/).pop();
  return lang === 'dart'
    ? ['pubspec.yaml', 'pubspec.lock', 'analysis_options.yaml'].includes(name)
    : ['Cargo.toml', 'Cargo.lock', 'rust-toolchain.toml'].includes(name);
}

function reason(lang, state) {
  if (!state.enabled) return 'disabled';
  if (state.pinned) return 'keep awake';
  if (state.busy) return 'debug or task';
  if (state.dirty.some(d => isTarget(d, lang))) return 'unsaved changes';
  if (state.focused && state.visible.some(d => isTarget(d, lang))) return 'visible';
  return null;
}

// Serialize asynchronous commands. If focus changes while stop is pending,
// immediately reconcile the new intent after the command finishes.
class Gate {
  sleeping = false;
  desired = false;
  pending = null;
  constructor(apply) { this.apply = apply; }
  set(sleep) {
    this.desired = sleep;
    if (this.pending) return this.pending;
    if (this.sleeping === sleep) return Promise.resolve();
    // Publish the promise before running callbacks that can re-enter set().
    this.pending = Promise.resolve().then(() => this.run());
    return this.pending;
  }
  async run() {
    try {
      while (this.desired !== this.sleeping) {
        const target = this.desired;
        await this.apply(target);
        this.sleeping = target;
      }
    } finally {
      this.pending = null;
    }
  }
}

class Clock {
  constructor(now) { this.last = {dart: now, rust: now}; }
  touch(doc, now) {
    for (const lang of Object.keys(this.last)) {
      if (isTarget(doc, lang)) this.last[lang] = now;
    }
  }
  evaluate(lang, state, now, minutes) {
    const blocked = reason(lang, state);
    if (blocked || now < this.last[lang]) this.last[lang] = now;
    const timeout = Number.isFinite(minutes) && minutes >= 1 && minutes <= 1440 ? minutes : 10;
    const sleep = now - this.last[lang] >= timeout * 60000;
    return {sleep, detail: blocked || (sleep ? 'idle' : 'waiting')};
  }
}
module.exports = { Gate, Clock, isTarget };
