// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import type { TokHud } from "../hud/hud";
import { onFrame } from "../lib/frame";
import { levelAt, type SpokenWord, speak, speechLength, wordsBy } from "../light/voice";
import { type LanguageCode, language } from "./phrases";

/**
 * idle: the key is up. listening: the key is down. locked: hands free after a long hold.
 * settling: the key is up and Tok waits for quiet. finishing: Tok waits for the result.
 * landing: the result travels to the cursor.
 */
export type Phase = "idle" | "listening" | "locked" | "settling" | "finishing" | "landing";

export interface Entry {
  id: number;
  text: string;
  language: LanguageCode;
}

export interface Snapshot {
  phase: Phase;
  language: LanguageCode;
  entries: readonly Entry[];
  /** The last press was too short to dictate anything. */
  tooShort: boolean;
}

/** Tok locks after 15 seconds by default. The page uses a shorter hold so visitors can see it. */
export const DEMO_LOCK_SECONDS = 5;
const TAP_SECONDS = 0.25;
/** Tok's default quiet window. The two waits after it are only long enough to see. */
const QUIET_MS = 250;
const FINISHING_MS = 480;
const LANDING_MS = 360;
const KEPT_ENTRIES = 2;

/** A scripted dictation. No microphone and no network: only the shape of a real turn. */
export class DictationDemo {
  private state: Snapshot = {
    phase: "idle",
    language: "en",
    entries: [],
    tooShort: false,
  };
  private readonly listeners = new Set<() => void>();
  private readonly turns: Record<LanguageCode, number> = { en: 0, hi: 0, mr: 0 };
  private hud: TokHud | null = null;
  private words: SpokenWord[] = [];
  private elapsed = 0;
  private spoken = "";
  private stop: (() => void) | undefined;
  private timers: ReturnType<typeof setTimeout>[] = [];

  readonly subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  };
  readonly snapshot = () => this.state;

  attach(hud: TokHud) {
    this.hud = hud;
    return () => {
      this.abandon();
      this.hud = null;
    };
  }

  /** Voice level this many seconds before now, or before the release if the key is up. */
  levelAgo(seconds: number): number {
    const time = this.elapsed - seconds;
    return time < 0 ? 0 : levelAt(this.words, time);
  }

  setLanguage(code: LanguageCode) {
    this.update({ language: code });
  }

  keyDown() {
    if (this.state.phase === "locked") return this.finish();
    if (this.state.phase !== "idle") return;
    const code = this.state.language;
    const { phrases } = language(code);
    this.words = speak(phrases[this.turns[code] % phrases.length] ?? "");
    this.elapsed = 0;
    this.spoken = "";
    this.clearTimers();
    this.hud?.showListening(DEMO_LOCK_SECONDS);
    this.update({ phase: "listening", tooShort: false });
    this.stop?.();
    this.stop = onFrame((dt) => this.listen(dt));
  }

  keyUp() {
    if (this.state.phase === "listening") this.finish();
  }

  /** For assistive technology, which sends one activation instead of a press and a release. */
  activate() {
    const { phase } = this.state;
    if (phase === "listening" || phase === "locked") this.finish();
    else this.keyDown();
  }

  /** Ends the turn without pasting. */
  abandon() {
    this.clearTimers();
    this.stop?.();
    this.stop = undefined;
    if (this.state.phase === "idle") return;
    this.hud?.hide();
    this.update({ phase: "idle" });
  }

  private update(change: Partial<Snapshot>) {
    this.state = { ...this.state, ...change };
    for (const listener of this.listeners) listener();
  }

  private after(ms: number, action: () => void) {
    this.timers.push(setTimeout(action, ms));
  }

  private clearTimers() {
    for (const timer of this.timers) clearTimeout(timer);
    this.timers = [];
  }

  private listen(dt: number) {
    this.elapsed += dt;
    this.hud?.setLevel(levelAt(this.words, this.elapsed));
    if (this.state.phase === "listening" && this.elapsed >= DEMO_LOCK_SECONDS) {
      this.hud?.showLocked();
      this.update({ phase: "locked" });
    }
    const spoken = wordsBy(this.words, this.elapsed);
    if (spoken === this.spoken) return;
    this.spoken = spoken;
    this.hud?.setText(spoken);
  }

  private finish() {
    this.stop?.();
    this.stop = undefined;
    if (this.elapsed < TAP_SECONDS || !this.spoken) {
      this.hud?.hide();
      this.update({ phase: "idle", tooShort: true });
      return;
    }
    const { language: code } = this.state;
    const text = this.spoken;
    // A pause at the end of a long hold is not worth replaying as the light drains back.
    this.elapsed = Math.min(this.elapsed, speechLength(this.words) + 0.4);
    this.hud?.showProcessing(text, true);
    this.update({ phase: "settling" });
    this.after(QUIET_MS, () => this.update({ phase: "finishing" }));
    this.after(QUIET_MS + FINISHING_MS, () => this.update({ phase: "landing" }));
    this.after(QUIET_MS + FINISHING_MS + LANDING_MS, () => {
      this.turns[code] += 1;
      this.hud?.showSuccess(text);
      const id = (this.state.entries.at(-1)?.id ?? 0) + 1;
      const kept = this.state.entries.slice(1 - KEPT_ENTRIES);
      this.update({ phase: "idle", entries: [...kept, { id, text, language: code }] });
    });
  }
}
