// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import { onFrame } from "../lib/frame";
import { BLOOM_DAMPING, type HudGeometry, hudGeometry, PILL, type Size } from "./geometry";
import { css, listeningColor, orbColor, Palette } from "./palette";
import { HudRenderer } from "./renderer";
import { Spring } from "./spring";

type State = "idle" | "listening" | "locked" | "processing" | "cancelled" | "success";

export interface HudOptions {
  hideWords?: boolean;
  reducedMotion?: boolean;
  /** Points to CSS pixels. */
  zoom?: number;
  /** Extra pixels for a parent that scales the overlay up. */
  sharpness?: number;
}

const COMPACT_WIDTH = 196;
const BAR_GAINS = [0.65, 1, 0.92, 0.6];
const PLACEHOLDER = "Speak, then release to paste";
const LOCK_HINT = "Release the key. Press again to finish.";
const FONT =
  '13.5px -apple-system, "SF Pro Text", "Anek Devanagari Variable", system-ui, sans-serif';

const ICONS: Partial<Record<State, string>> = {
  success: '<path d="M4.5 9.5 7.5 12.5 13.5 5.5"/>',
  locked:
    '<rect x="4" y="7.5" width="10" height="7.5" rx="2" fill="currentColor" stroke="none"/><path d="M5.8 8V5.9a3.2 3.2 0 0 1 6.4 0V8" stroke-width="2"/>',
  processing: '<path class="hud-spin" d="M15.8 9A6.8 6.8 0 1 0 9 15.8"/>',
  cancelled: '<path d="M5 5l8 8M13 5l-8 8"/>',
};

const MARKUP = `
  <canvas></canvas>
  <div class="hud-plate"></div>
  <div class="hud-body">
    <svg class="hud-icon" viewBox="0 0 18 18" width="18" height="18"></svg>
    <span class="hud-title"></span>
    <span class="hud-bars">${"<i></i>".repeat(4)}</span>
    <span class="hud-words"><span></span></span>
  </div>
  <svg class="hud-strokes"><path class="hud-ring"/><path class="hud-ripple"/></svg>`;

/** Port of `FloatingHUD` in Sources/HUD. It draws the overlay and knows nothing about dictation. */
export class TokHud {
  private readonly stage = document.createElement("div");
  private readonly canvas: HTMLCanvasElement;
  private readonly plate: HTMLElement;
  private readonly body: HTMLElement;
  private readonly icon: SVGElement;
  private readonly title: HTMLElement;
  private readonly words: HTMLElement;
  private readonly bars: HTMLElement[];
  private readonly strokes: SVGElement;
  private readonly ring: SVGPathElement;
  private readonly ripple: SVGPathElement;
  private readonly renderer: HudRenderer | null;
  private readonly measure = document.createElement("canvas").getContext("2d");
  private readonly observer: ResizeObserver;

  private bounds: Size = { width: 0, height: 0 };
  private state: State = "idle";
  private readonly presence = new Spring({ stiffness: 420 });
  private readonly width = new Spring({
    value: PILL.minWidth,
    stiffness: 380,
    dampingRatio: 0.86,
    epsilon: 0.05,
  });
  private readonly levels = [0.12, 0.12, 0.12, 0.12];
  private phase = 0;
  private audio = 0;
  private lockAfter = 0;
  private listenedFor = 0;
  private lockPulse = 0;
  private rippleAge = 1;
  private stop: (() => void) | undefined;
  private hideTimer: ReturnType<typeof setTimeout> | undefined;

  constructor(
    private readonly host: HTMLElement,
    private options: HudOptions,
  ) {
    this.stage.className = "hud-stage";
    this.stage.innerHTML = MARKUP;
    const find = <T extends Element>(selector: string) => {
      const element = this.stage.querySelector<T>(selector);
      if (!element) throw new Error(`Overlay markup has no ${selector}`);
      return element;
    };
    this.canvas = find("canvas");
    this.plate = find(".hud-plate");
    this.body = find(".hud-body");
    this.icon = find(".hud-icon");
    this.title = find(".hud-title");
    this.words = find(".hud-words");
    this.strokes = find(".hud-strokes");
    this.ring = find(".hud-ring");
    this.ripple = find(".hud-ripple");
    this.bars = [...this.stage.querySelectorAll<HTMLElement>(".hud-bars i")];
    this.bars.forEach((bar, i) => {
      bar.style.color = css(orbColor(i * 0.07));
    });
    this.renderer = HudRenderer.create(this.canvas);
    host.append(this.stage);
    this.observer = new ResizeObserver(() => this.layout());
    this.observer.observe(host);
    this.layout();
  }

  destroy() {
    clearTimeout(this.hideTimer);
    this.stop?.();
    this.observer.disconnect();
    this.renderer?.destroy();
    this.stage.remove();
  }

  configure(options: Partial<HudOptions>) {
    this.options = { ...this.options, ...options };
    this.layout();
  }

  get visible() {
    return this.presence.target === 1;
  }

  private get recording() {
    return this.state === "listening" || this.state === "locked";
  }

  private get maxWidth() {
    return Math.min(PILL.maxWidth, this.bounds.width - PILL.bleed * 2);
  }

  private get minWidth() {
    return Math.min(PILL.minWidth, this.maxWidth);
  }

  private layout() {
    const zoom = this.options.zoom ?? 1;
    this.bounds = {
      width: Math.min(this.host.clientWidth / zoom, PILL.maxWidth + PILL.bleed * 2),
      height: PILL.height + PILL.bleed * 2,
    };
    this.stage.style.width = `${this.bounds.width}px`;
    this.stage.style.height = `${this.bounds.height}px`;
    this.stage.style.transform = `translateX(-50%) scale(${zoom})`;
    this.renderer?.resize(this.bounds, this.pixelScale);
    const floor = this.state === "processing" ? COMPACT_WIDTH : this.minWidth;
    this.width.target = Math.min(Math.max(this.width.target, floor), this.maxWidth);
    if (this.state === "idle") this.width.snap();
    this.paint();
  }

  private get pixelScale() {
    return Math.min(devicePixelRatio * (this.options.zoom ?? 1) * (this.options.sharpness ?? 1), 4);
  }

  showListening(lockAfter = 0) {
    this.lockAfter = lockAfter;
    this.listenedFor = 0;
    this.audio = 0;
    this.show("listening", "Listening", PLACEHOLDER, 0.45);
  }

  showLocked() {
    this.lockPulse = 1;
    this.show("locked", "Locked", LOCK_HINT, 0.7);
    this.width.target = Math.max(this.width.target, this.needed(LOCK_HINT));
  }

  /** `compact` tucks the overlay in while it waits, so the change reads from across the page. */
  showProcessing(text: string, compact = false) {
    this.show("processing", "Finishing", compact ? "Finishing…" : text || "Finishing…", 0.7);
    this.width.target = compact ? COMPACT_WIDTH : this.needed(text);
  }

  /** Tok leaves the result up for 850 milliseconds. Zero keeps it until the next state. */
  showSuccess(text: string, linger = 850) {
    this.show("success", "Done", text, 1, linger);
    this.width.target = this.needed(this.options.hideWords ? "" : text);
    if (!this.options.reducedMotion) this.rippleAge = 0;
  }

  showCancelled(message = "Cancelled") {
    this.show("cancelled", "Cancelled", message, 0.85, 1600);
  }

  hide() {
    clearTimeout(this.hideTimer);
    this.lockAfter = 0;
    this.presence.stiffness = 700;
    this.presence.dampingRatio = 1;
    this.presence.target = 0;
    this.run();
  }

  setLevel(level: number) {
    this.audio = level;
  }

  setText(text: string) {
    if (!this.recording) return;
    this.write(this.options.hideWords ? "Speaking…" : text, 1, true);
    this.width.target = this.needed(this.options.hideWords ? "" : text);
  }

  private show(next: State, title: string, text: string, alpha: number, linger = 0) {
    clearTimeout(this.hideTimer);
    if (!this.visible || next === "listening") {
      this.presence.stiffness = 420;
      this.presence.dampingRatio = BLOOM_DAMPING;
      this.width.target = this.minWidth;
      if (this.presence.value < 0.05) this.width.snap();
      this.presence.target = 1;
    }
    this.state = next;
    this.title.textContent = title;
    this.title.style.color =
      next === "listening"
        ? "oklch(100% 0 0 / 0.62)"
        : css(next === "success" ? Palette.success : Palette.accentLight);
    this.icon.innerHTML = ICONS[next] ?? "";
    this.icon.style.color = this.title.style.color;
    const secret = this.options.hideWords && next !== "listening" && next !== "cancelled";
    this.write(secret ? title : text, alpha);
    if (linger) this.hideTimer = setTimeout(() => this.hide(), linger);
    this.run();
  }

  private write(text: string, alpha: number, caret = false) {
    const line = this.words.firstElementChild as HTMLElement;
    line.textContent = text;
    line.classList.toggle("hud-caret", caret);
    line.style.opacity = String(alpha);
    // Live text keeps its newest words in view, like head truncation on macOS.
    this.words.classList.toggle("hud-tail", caret && this.textWidth(text) + 40 > this.maxWidth);
  }

  private textWidth(text: string) {
    if (!this.measure) return 0;
    this.measure.font = FONT;
    return this.measure.measureText(text).width;
  }

  private needed(text: string) {
    return Math.min(this.maxWidth, Math.max(this.minWidth, this.textWidth(text) + 64));
  }

  private run() {
    if (this.options.reducedMotion) {
      this.presence.snap();
      this.width.snap();
    }
    this.stop ??= onFrame((dt) => this.tick(dt));
  }

  private tick(dt: number) {
    if (this.options.reducedMotion) {
      this.width.snap();
    } else {
      this.presence.step(dt);
      this.width.step(dt);
      if (this.recording) this.phase += dt;
    }
    this.lockPulse *= Math.exp(-dt * 6);
    this.rippleAge += dt / 0.55;
    if (this.recording) this.listenedFor += dt;
    this.paint();
    const moving = !this.presence.settled || !this.width.settled || this.rippleAge < 1;
    if (moving || this.recording) return;
    if (!this.visible) this.state = "idle";
    this.stop?.();
    this.stop = undefined;
    this.paint();
  }

  private paint() {
    const g = hudGeometry(
      this.bounds.width,
      this.presence.value,
      Math.max(this.width.value, this.minWidth * 0.5),
    );
    const visible = this.state !== "idle" && g.surface > 0.001;
    this.stage.style.visibility = visible ? "visible" : "hidden";
    if (!visible) return;
    this.stage.style.opacity = String(g.surface);

    const gpu = this.renderer !== null && !this.renderer.lost;
    const box = `translate(${g.x}px, ${g.y}px)`;
    for (const element of [this.plate, this.body]) {
      element.style.transform = box;
      element.style.width = `${g.width}px`;
      element.style.height = `${g.height}px`;
      element.style.borderRadius = `${g.radius}px`;
    }
    this.plate.dataset.kind = gpu ? "glass" : "solid";
    this.paintBars();
    this.paintStrokes(g);

    const listening = this.state === "listening";
    const angle = listening ? (this.phase * 0.6) % 1 : 0;
    this.renderer?.draw(
      {
        geometry: g,
        energy: this.recording ? 0.3 + 0.7 * this.audio : 0.55,
        plate: 0.8,
        level: listening ? this.audio : -1,
        angle,
        tint: this.state === "success" ? Palette.success : listeningColor(this.phase * 0.072),
        lobes: [orbColor(angle), orbColor(angle + 1 / 3), orbColor(angle + 2 / 3)],
      },
      this.bounds,
      this.pixelScale,
    );
  }

  private paintBars() {
    this.bars.forEach((bar, i) => {
      const gain = BAR_GAINS[i] ?? 1;
      const level = this.recording
        ? (this.levels[i] ?? 0) * 0.25 + Math.max(0.08, this.audio) * gain * 0.75
        : 0.12;
      this.levels[i] = level;
      bar.style.height = `${Math.max(4, level * 12)}px`;
    });
  }

  private paintStrokes(g: HudGeometry) {
    this.strokes.setAttribute("viewBox", `0 0 ${this.bounds.width} ${this.bounds.height}`);
    const locked = this.state === "locked";
    const timed = this.state === "listening" && this.lockAfter > 0;
    const progress = locked ? 1 : timed ? Math.min(1, this.listenedFor / this.lockAfter) : 0;
    this.ring.style.visibility = progress > 0 ? "inherit" : "hidden";
    if (progress > 0) {
      this.ring.setAttribute("d", outline(g, -3));
      this.ring.setAttribute("pathLength", "1");
      this.ring.style.strokeDasharray = `${progress} 1.1`;
      this.ring.style.stroke = css(locked ? Palette.accentLight : orbColor(progress * 0.75));
      this.ring.style.strokeWidth = String(2.5 + 2 * this.lockPulse);
      this.ring.style.opacity = String(locked ? 0.45 + 0.55 * this.lockPulse : 0.9);
    }
    const age = 1 - (1 - Math.min(1, this.rippleAge)) ** 2;
    this.ripple.style.visibility = age < 1 ? "inherit" : "hidden";
    if (age < 1) {
      this.ripple.setAttribute("d", outline(g, 18 * age));
      this.ripple.style.stroke = css(Palette.success);
      this.ripple.style.opacity = String(0.9 * (1 - age));
      this.ripple.style.strokeWidth = String(3 - 2 * age);
    }
  }
}

/** Rounded outline that starts at the top center and runs clockwise. */
function outline(g: HudGeometry, outset: number): string {
  const left = g.x - outset;
  const top = g.y - outset;
  const right = g.x + g.width + outset;
  const bottom = g.y + g.height + outset;
  const r = Math.max(0, Math.min(g.radius + outset, (bottom - top) / 2));
  const arc = (x: number, y: number) => `A${r} ${r} 0 0 1 ${x} ${y}`;
  return [
    `M${(left + right) / 2} ${top}H${right - r}`,
    arc(right, top + r),
    `V${bottom - r}`,
    arc(right - r, bottom),
    `H${left + r}`,
    arc(left, bottom - r),
    `V${top + r}`,
    arc(left + r, top),
    "Z",
  ].join("");
}
