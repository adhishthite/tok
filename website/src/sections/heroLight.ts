// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import type { DictationDemo } from "../demo/dictation";
import { Spring } from "../hud/spring";
import { clamp, smooth } from "../lib/math";
import { COBALT, ELECTRIC, ICE, SKY, spectrum } from "../light/colors";
import { LightRenderer } from "../light/renderer";
import { CHUNK_SECONDS } from "../light/voice";

const DRAIN_SECONDS = 0.55;

/**
 * The key is the lit core of the app icon. Each capsule beside it is one 100 ms chunk of speech.
 * New chunks are white and sit at the key. Older ones move out and cool to violet.
 */
export class HeroLight {
  private readonly canvas = document.createElement("canvas");
  private readonly renderer: LightRenderer | null;
  private readonly drive = new Spring({ stiffness: 220 });
  private readonly charge = new Spring({ stiffness: 160, dampingRatio: 0.8 });
  private drain = 1;

  constructor(
    private readonly host: HTMLElement,
    private readonly key: HTMLElement,
    private readonly demo: DictationDemo,
  ) {
    host.append(this.canvas);
    this.renderer = LightRenderer.create(this.canvas);
  }

  destroy() {
    this.renderer?.destroy();
    this.canvas.remove();
  }

  frame(dt: number, now: number, still: boolean) {
    const { renderer } = this;
    if (!renderer) return;
    const box = this.host.getBoundingClientRect();
    const key = this.key.getBoundingClientRect();
    renderer.resize(this.host.clientWidth, this.host.clientHeight);

    const { phase } = this.demo.snapshot();
    const recording = phase === "listening" || phase === "locked";
    const waiting = phase === "settling" || phase === "finishing";
    this.drive.target = recording ? 1 : 0;
    this.charge.target = waiting ? 1 : 0;
    this.drive.step(dt);
    this.charge.step(dt);
    if (recording) this.drain = 0;
    else this.drain = Math.min(1, this.drain + dt / DRAIN_SECONDS);

    const x = key.left - box.left + key.width / 2;
    const y = key.top - box.top + key.height / 2;
    const pitch = clamp(renderer.width / 58, 17, 26);
    const from = key.width / 2 + pitch * 1.1;
    const count = Math.ceil((Math.max(x, renderer.width - x) - from) / pitch) + 1;
    const pull = smooth(this.drain);
    const tall = renderer.height * 0.37;
    const voice = recording ? this.demo.levelAgo(0) : 0;

    renderer.light({
      x,
      y,
      width: key.width * 0.7,
      height: key.height * 0.5,
      color: COBALT,
      fill: 0,
      heat: 0,
      reach: 74 + 26 * voice,
      power: 0.2 + 0.42 * this.drive.value + 0.3 * voice + 0.42 * this.charge.value,
    });
    renderer.light({
      x,
      y,
      width: key.width - 14,
      height: key.height - 14,
      color: this.charge.value > this.drive.value ? ICE : SKY,
      fill: 0,
      heat: 0,
      reach: 13 + 10 * voice,
      power: 0.75 * this.drive.value + 0.95 * this.charge.value,
    });

    for (let i = 0; i < count; i++) {
      const t = i / Math.max(1, count - 1);
      // On release every chunk runs back into the key, the newest first.
      const level =
        this.drain < 1 ? this.demo.levelAgo((i + pull * count) * CHUNK_SECONDS) * (1 - pull) : 0;
      const rest = still ? 0 : 0.012 * (1 + Math.sin(now * 1.1 - i * 0.42));
      const lift = clamp(level + rest);
      const height = 6 + tall * lift * (1 - 0.3 * t);
      const fade = 1 - 0.55 * t;
      const width = pitch * 0.4;
      for (const side of [-1, 1]) {
        renderer.light({
          x: x + side * (from + i * pitch),
          y,
          width,
          height: Math.max(width, height),
          color: level > 0.02 ? spectrum(t * 1.05) : ELECTRIC,
          fill: (0.2 + 0.8 * Math.min(1, level * 5)) * fade,
          heat: Math.max(0, 0.95 - t * 1.6) * Math.min(1, level * 4),
          reach: 7 + 12 * level,
          power: (0.04 + 0.75 * Math.min(1, level * 2)) * fade,
        });
      }
    }
    renderer.draw();
  }
}
