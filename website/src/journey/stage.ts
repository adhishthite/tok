// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import { PILL } from "../hud/geometry";
import { TokHud } from "../hud/hud";
import { Spring } from "../hud/spring";
import { clamp, mix, smooth } from "../lib/math";
import { blend, COBALT, ELECTRIC, ICE, SKY, SMOKE, spectrum, VIOLET } from "../light/colors";
import { LightRenderer } from "../light/renderer";
import { CHUNK_SECONDS, levelAt, type SpokenWord, speechLength } from "../light/voice";
import type { JourneyFrame, StepId } from "./timeline";

interface Point {
  x: number;
  y: number;
}

/** Where things stand on the bench, in points. The camera decides what is on screen. */
interface Bench {
  /** Unit vector from the key to the cursor. */
  along: Point;
  key: Point;
  keySize: number;
  overlay: Point;
  overlayZoom: number;
  /** The beam runs between these distances from the key. */
  beam: [number, number];
  shutter: Point;
  shutterSize: [number, number];
  routes: [number, number];
  routeGap: number;
  gate: Point;
  text: Point;
  overlayAtText: Point;
  views: Record<StepId | "start", { x: number; y: number; zoom: number }>;
}

const LANDSCAPE: Bench = {
  along: { x: 1, y: 0 },
  key: { x: 0, y: 0 },
  keySize: 190,
  overlay: { x: 930, y: 0 },
  overlayZoom: 1.55,
  beam: [128, 634],
  shutter: { x: 400, y: 0 },
  shutterSize: [330, 150],
  routes: [1140, 1610],
  routeGap: 92,
  gate: { x: 1712, y: 0 },
  text: { x: 2560, y: 40 },
  overlayAtText: { x: 2560, y: -240 },
  views: {
    start: { x: -40, y: 0, zoom: 1.7 },
    down: { x: 490, y: 0, zoom: 0.92 },
    speak: { x: 560, y: 0, zoom: 0.94 },
    up: { x: 490, y: 0, zoom: 0.98 },
    stall: { x: 1252, y: 0, zoom: 1.1 },
    paste: { x: 2430, y: -20, zoom: 1.1 },
  },
};

const PORTRAIT: Bench = {
  along: { x: 0, y: -1 },
  key: { x: 0, y: 0 },
  keySize: 122,
  overlay: { x: 0, y: -350 },
  overlayZoom: 1,
  beam: [82, 306],
  shutter: { x: 0, y: -194 },
  shutterSize: [130, 150],
  routes: [420, 700],
  routeGap: 52,
  gate: { x: 0, y: -786 },
  text: { x: 0, y: -1290 },
  overlayAtText: { x: 0, y: -1500 },
  views: {
    start: { x: 0, y: 10, zoom: 1.75 },
    down: { x: 0, y: -128, zoom: 0.88 },
    speak: { x: 0, y: -133, zoom: 0.9 },
    up: { x: 0, y: -133, zoom: 0.9 },
    stall: { x: 0, y: -544, zoom: 0.93 },
    paste: { x: 0, y: -1350, zoom: 1 },
  },
};

const PITCH = 23;
/** Size of the last word as it crosses the beam, in chunks. */
const LAST_WORD = 2.6;

export interface StageParts {
  stage: HTMLElement;
  light: HTMLElement;
  world: HTMLElement;
  key: HTMLElement;
  overlay: HTMLElement;
  routes: HTMLElement;
  text: HTMLElement;
  spark: HTMLElement;
}

const critical = (stiffness: number, value = 0) => new Spring({ stiffness, value });

/** Moves a camera along the bench and draws the light on it. It holds no idea of scrolling. */
export class JourneyStage {
  private readonly canvas = document.createElement("canvas");
  private readonly renderer: LightRenderer | null;
  private readonly hud: TokHud;
  private readonly observer: ResizeObserver;
  private bench: Bench = LANDSCAPE;
  private fit = 1;
  private size = { width: 0, height: 0 };
  private overlayState: JourneyFrame["overlay"] = "hidden";
  private overlayText = "";
  private started = false;

  private readonly camera = {
    x: critical(46),
    y: critical(46),
    zoom: critical(46, 1),
  };
  private readonly springs = {
    key: critical(320),
    flow: critical(70),
    trail: critical(50),
    shutter: critical(120),
    calm: critical(160),
    first: critical(160),
    backupOpen: new Spring({ stiffness: 170, dampingRatio: 0.72 }),
    backup: critical(200),
    settled: new Spring({ stiffness: 210, dampingRatio: 0.55 }),
    flight: critical(180),
    overlay: critical(44),
    routes: critical(90),
  };

  constructor(
    private readonly parts: StageParts,
    private readonly reducedMotion: boolean,
  ) {
    parts.light.append(this.canvas);
    this.renderer = LightRenderer.create(this.canvas);
    this.hud = new TokHud(parts.overlay, {
      sharpness: 1.2,
      reducedMotion,
    });
    this.observer = new ResizeObserver(() => this.layout());
    this.observer.observe(parts.stage);
    this.layout();
  }

  destroy() {
    this.observer.disconnect();
    this.hud.destroy();
    this.renderer?.destroy();
    this.canvas.remove();
  }

  private layout() {
    const { stage, world, text, overlay } = this.parts;
    const [width, height] = [stage.clientWidth, stage.clientHeight];
    this.size = { width, height };
    const portrait = width < 760 || width / height < 0.95;
    this.bench = portrait ? PORTRAIT : LANDSCAPE;
    this.fit = portrait
      ? clamp(Math.min(width / 390, height / 780), 0.72, 1.5)
      : clamp(Math.min(width / 1440, height / 780), 0.55, 1.5);
    stage.dataset.bench = portrait ? "portrait" : "landscape";
    const { key, keySize, text: page, overlayZoom } = this.bench;
    world.style.setProperty("--key-size", `${keySize}px`);
    place(this.parts.key, key);
    place(text, page);
    place(this.parts.routes, { x: (this.bench.routes[0] + this.bench.routes[1]) / 2, y: 0 });
    if (portrait) place(this.parts.routes, { x: 0, y: -this.bench.routes[0] - 140 });
    const widest = portrait ? 352 : PILL.maxWidth;
    overlay.style.width = `${(widest + PILL.bleed * 2) * overlayZoom}px`;
    overlay.style.height = `${(PILL.height + PILL.bleed * 2) * overlayZoom}px`;
    this.hud.configure({ zoom: overlayZoom });
    this.renderer?.resize(width, height);
    this.started = false;
  }

  frame(state: JourneyFrame, words: SpokenWord[], dt: number, now: number) {
    if (this.size.width === 0) return;
    this.aim(state);
    this.showOverlay(state, words);
    const all = [...Object.values(this.camera), ...Object.values(this.springs)];
    for (const spring of all) {
      if (this.reducedMotion || !this.started) spring.snap();
      else spring.step(dt);
    }
    this.started = true;
    // The bench keeps talking while a visitor stops to read. Only the words wait for the scroll.
    const loop = speechLength(words) + 0.5;
    const clock = this.reducedMotion ? loop * 0.4 : now % loop;
    const level = (ago: number) => levelAt(words, (((clock - ago) % loop) + loop) % loop);
    if (state.overlay === "listening") {
      this.hud.setLevel(level(0) * this.springs.flow.value);
    }
    this.moveWorld(state);
    this.drawLight(state, level);
  }

  private aim(state: JourneyFrame) {
    const { views } = this.bench;
    const view = state.step === "down" && !state.keyDown ? views.start : views[state.step];
    this.camera.x.target = view.x;
    this.camera.y.target = view.y;
    this.camera.zoom.target = view.zoom;
    const { springs } = this;
    springs.key.target = state.keyDown ? 1 : 0;
    // The microphone only stirs on key down. The voice fills the beam in the next step.
    springs.flow.target = state.flowing ? (state.step === "down" ? 0.34 : 1) : 0;
    springs.trail.target = state.index === 2 || state.flowing ? 1 : 0;
    springs.shutter.target = state.step === "up" && !state.keyDown ? 1 : 0;
    springs.calm.target = state.calm;
    springs.first.target = state.first;
    springs.backupOpen.target = state.backupOpen ? 1 : 0;
    springs.backup.target = state.backup;
    springs.settled.target = state.settled ? 1 : 0;
    springs.flight.target = state.flight;
    springs.routes.target = state.step === "stall" ? 1 : 0;
    springs.overlay.target = state.step === "paste" ? 1 : 0;
  }

  private showOverlay(state: JourneyFrame, words: SpokenWord[]) {
    const count = Math.round(state.spoken * words.length);
    const spoken = words
      .slice(0, count)
      .map(({ text }) => text)
      .join(" ");
    const full = words.map(({ text }) => text).join(" ");
    const changed = state.overlay !== this.overlayState;
    this.overlayState = state.overlay;
    if (changed) {
      this.overlayText = "";
      if (state.overlay === "hidden") this.hud.hide();
      if (state.overlay === "listening") this.hud.showListening();
      if (state.overlay === "finishing") this.hud.showProcessing(full, true);
      if (state.overlay === "done") this.hud.showSuccess(full, 0);
    }
    if (state.overlay !== "listening" || spoken === this.overlayText) return;
    this.overlayText = spoken;
    if (spoken) this.hud.setText(spoken);
    else this.hud.showListening();
  }

  private get zoom() {
    return this.camera.zoom.value * this.fit;
  }

  /** Bench point to stage pixels. `depth` below 1 is behind the bench and above 1 is in front. */
  private project({ x, y }: Point, depth = 1): Point {
    const center = this.bench === PORTRAIT ? 0.62 : 0.56;
    return {
      x: this.size.width / 2 + (x - this.camera.x.value) * this.zoom * depth,
      y: this.size.height * center + (y - this.camera.y.value) * this.zoom * depth,
    };
  }

  private moveWorld(state: JourneyFrame) {
    const { world, stage, overlay, spark, key, text } = this.parts;
    const { bench, springs } = this;
    const origin = this.project({ x: 0, y: 0 });
    world.style.transform = `translate(${origin.x}px, ${origin.y}px) scale(${this.zoom})`;
    stage.dataset.step = state.step;
    key.dataset.down = String(state.keyDown);
    key.dataset.lit = String(state.keyDown);

    const f = smooth(clamp(springs.overlay.value));
    place(overlay, {
      x: mix(bench.overlay.x, bench.overlayAtText.x, f),
      y: mix(bench.overlay.y, bench.overlayAtText.y, f),
    });

    text.style.opacity = String(clamp(springs.overlay.value * 2.4 - 0.4));

    const flight = springs.flight.value;
    const flying = flight > 0.002 && !state.pasted && state.step === "paste";
    spark.style.opacity = flying ? "1" : "0";
    if (!flying) return;
    const caret = text.querySelector(".caret")?.getBoundingClientRect();
    const frame = stage.getBoundingClientRect();
    if (!caret) return;
    const from = this.project(bench.gate);
    const to = {
      x: caret.left - frame.left + caret.width / 2,
      y: caret.top - frame.top + caret.height / 2,
    };
    const t = smooth(clamp(flight));
    const arc = Math.sin(Math.PI * t) * -70 * this.fit;
    spark.style.transform = `translate(${mix(from.x, to.x, t)}px, ${mix(from.y, to.y, t) + arc}px) translate(-50%, -50%) scale(${mix(1.3, 0.15, t) * this.fit}, ${mix(2.2, caret.height / 60, t)})`;
  }

  private shutterGap() {
    // Open while the last word passes, then almost shut.
    const closed = smooth(clamp((this.springs.calm.value - 0.35) / 0.65));
    return mix(this.bench === PORTRAIT ? 30 : 44, 7, closed);
  }

  private drawLight(state: JourneyFrame, level: (ago: number) => number) {
    const { renderer, bench, springs, zoom } = this;
    if (!renderer) return;
    const key = this.project(bench.key);
    const press = springs.key.value;
    const flow = springs.flow.value;
    const voice = level(0) * flow;
    const pool = (at: Point, color: typeof ICE, reach: number, power: number) =>
      renderer.light({
        ...at,
        width: 80 * zoom,
        height: 80 * zoom,
        color,
        fill: 0,
        heat: 0,
        reach: reach * zoom,
        power,
      });

    // Room light. It hangs far behind the bench, so it slides at a different speed.
    const behind = this.project({ x: bench.overlay.x * 0.6, y: bench.overlay.y * 0.6 }, 0.45);
    const flown = clamp(springs.flight.value);
    pool(behind, VIOLET, 190, 0.2 + 0.16 * flow);
    pool(
      this.project(bench.gate),
      COBALT,
      170,
      (0.1 + 0.3 * clamp(springs.settled.value)) * (1 - flown),
    );
    pool(this.project(bench.text), COBALT, 210, 0.12 + 0.4 * flown);
    this.drawDust();

    pool(key, COBALT, 90, 0.1 + 0.55 * press + 0.25 * voice);
    renderer.light({
      ...key,
      width: (bench.keySize - 20) * zoom,
      height: (bench.keySize - 20) * zoom,
      color: SKY,
      fill: 0,
      heat: 0,
      reach: (12 + 9 * voice) * zoom,
      power: 0.9 * press,
    });

    this.drawBeam(level);
    if (springs.shutter.value > 0.002) this.drawShutters();
    this.drawRoutes(state);
    renderer.draw();
  }

  /** Motes in front of and behind the bench. They exist to give the camera something to pass. */
  private drawDust() {
    const { renderer, bench, zoom } = this;
    const count = 26;
    for (let i = 0; i < count; i++) {
      const [a, b] = [(i * 0.618034) % 1, (i * 0.754878) % 1];
      const depth = 0.4 + 1.2 * ((i * 0.569841) % 1);
      const length = bench.text.x + bench.text.y * -1 + 500;
      const at =
        bench === PORTRAIT
          ? { x: (b - 0.5) * 760, y: 200 - a * length }
          : { x: a * length - 300, y: (b - 0.5) * 900 };
      const size = (depth > 1.2 ? 7 : 3) * zoom * depth;
      renderer?.light({
        ...this.project(at, depth),
        width: size,
        height: size * 3.4,
        color: depth > 1.2 ? COBALT : ELECTRIC,
        fill: depth > 1.2 ? 0 : 0.24,
        heat: 0,
        reach: (depth > 1.2 ? 13 : 5) * zoom,
        power: depth > 1.2 ? 0.2 : 0.12,
      });
    }
  }

  private drawBeam(level: (ago: number) => number) {
    const { renderer, bench, springs, zoom } = this;
    const trail = springs.trail.value;
    if (trail < 0.004) return;
    const portrait = bench === PORTRAIT;
    const [from, to] = bench.beam;
    const count = Math.floor((to - from) / PITCH) + 1;
    const flow = springs.flow.value;
    for (let i = 0; i < count; i++) {
      const t = i / (count - 1);
      const reached = clamp(flow * (count + 3) - i);
      // After release one last word crosses the beam before the glass closes behind it.
      const last =
        springs.shutter.value *
        Math.exp(-(((i - springs.calm.value * (count + 6)) / LAST_WORD) ** 2)) *
        (0.55 + 0.45 * Math.sin(i * 2.4) ** 2);
      const lift = Math.max(level(i * CHUNK_SECONDS) * reached * flow, last * 0.62);
      const distance = from + i * PITCH;
      const at = this.project({ x: distance * bench.along.x, y: distance * bench.along.y });
      const thick = PITCH * 0.42;
      const long = Math.max(thick, thick + lift * (portrait ? 190 : 260));
      // Sound leaves the key violet and is almost text by the time it reaches the overlay.
      const color = spectrum(0.95 - t * 0.85);
      renderer?.light({
        ...at,
        width: (portrait ? long : thick) * zoom,
        height: (portrait ? thick : long) * zoom,
        color,
        fill: trail * mix(0.4, 1, Math.max(reached * flow, Math.min(1, last * 2))),
        heat: t * 0.95 * Math.max(flow, last),
        reach: (7 + 14 * lift) * zoom,
        power: trail * (0.12 + 0.7 * lift + 0.14 * flow),
      });
    }
  }

  private drawShutters() {
    const { renderer, bench, springs, zoom } = this;
    const [w, h] = bench.shutterSize;
    const gap = this.shutterGap();
    const enter = (1 - clamp(springs.shutter.value)) * 120;
    const calm = clamp((springs.calm.value - 0.5) * 2);
    for (const sign of [-1, 1]) {
      const at =
        bench === PORTRAIT
          ? { x: sign * (gap + w / 2 + enter), y: bench.shutter.y }
          : { x: bench.shutter.x, y: sign * (gap + h / 2 + enter) };
      renderer?.glass({
        ...this.project(at),
        width: w * zoom,
        height: h * zoom,
        radius: 40 * zoom,
        tint: blend(COBALT, SMOKE, calm * 0.7),
        smoke: 0.26,
        bend: 58 * zoom,
        opacity: clamp(springs.shutter.value),
      });
    }
    // The slit of light that is left once they close.
    renderer?.light({
      ...this.project(bench.shutter),
      width: (bench === PORTRAIT ? 3 : w * 0.9) * zoom,
      height: (bench === PORTRAIT ? h * 0.9 : 3) * zoom,
      color: SKY,
      fill: 0.8 * smooth(calm) * springs.shutter.value,
      heat: 0.7,
      reach: 16 * zoom,
      power: 0.6 * smooth(calm) * springs.shutter.value,
    });
  }

  private drawRoutes(state: JourneyFrame) {
    const { renderer, bench, springs, zoom } = this;
    const portrait = bench === PORTRAIT;
    const [from, to] = bench.routes;
    const length = to - from;
    const thick = 58;
    const point = (distance: number, sign: number): Point =>
      portrait
        ? { x: sign * bench.routeGap, y: -distance }
        : { x: distance, y: sign * bench.routeGap };
    const settled = clamp(springs.settled.value, 0, 1.2);
    const stalled = state.stalled && !state.settled;
    const shown = clamp(springs.routes.value);
    if (shown > 0.004) {
      const route = (sign: number, progress: number, open: number, dim: number) => {
        const along = (a: number) => from + thick / 2 + (length - thick) * a;
        const reach = Math.max(0.001, progress) * (length - thick);
        const mid = this.project(point(along(0) + reach / 2, sign));
        const tail = reach + 16;
        renderer?.light({
          ...mid,
          width: (portrait ? 14 : tail) * zoom,
          height: (portrait ? tail : 14) * zoom,
          color: dim < 0.5 ? VIOLET : ELECTRIC,
          fill: progress > 0.002 ? 0.75 * dim * open : 0,
          heat: 0.1,
          reach: 12 * zoom,
          power: progress > 0.002 ? 0.5 * dim * open : 0,
        });
        renderer?.light({
          ...this.project(point(along(progress), sign)),
          width: 22 * zoom,
          height: 22 * zoom,
          color: dim < 0.5 ? COBALT : ICE,
          fill: progress > 0.002 ? open * Math.max(0.3, dim) : 0,
          heat: dim,
          reach: 20 * zoom,
          power: progress > 0.002 ? open * dim : 0,
        });
        renderer?.glass({
          ...this.project(point((from + to) / 2, sign)),
          width: (portrait ? thick : length) * zoom,
          height: (portrait ? length : thick) * zoom,
          radius: (thick / 2) * zoom,
          tint: SMOKE,
          smoke: 0.38,
          bend: 14 * zoom,
          opacity: open,
        });
      };
      route(-1, springs.first.value, shown, state.settled ? 0.18 : stalled ? 0.42 : 1);
      // The second route is always there, dark until it is needed.
      route(1, springs.backup.value, shown * (0.3 + 0.7 * clamp(springs.backupOpen.value)), 1);
    }

    // The settle point: one lit core, the same shape as the center of the app icon.
    const gone = state.step === "paste" && springs.flight.value > 0.002 ? 0 : 1;
    const [w, h] = portrait ? [96, 26] : [30, 132];
    renderer?.light({
      ...this.project(bench.gate),
      width: w * zoom * (0.8 + 0.2 * settled),
      height: h * zoom * (0.8 + 0.2 * settled),
      color: blend(COBALT, SKY, clamp(settled)),
      fill: gone * (0.22 + 0.78 * clamp(settled)),
      heat: clamp(settled),
      reach: (10 + 24 * settled) * zoom,
      power: gone * (0.12 + 0.88 * clamp(settled)),
    });
  }
}

function place(element: HTMLElement, { x, y }: Point) {
  element.style.transform = `translate(${x}px, ${y}px) translate(-50%, -50%)`;
}
