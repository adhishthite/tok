// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

/**
 * The `Palette` enum from Sources/HUD/HUDRenderer.swift, written in OKLCH.
 * The app stores these colors as Display P3. `toDisplayP3` gives those channels back for WebGL.
 */

/** Lightness 0 to 1, chroma, hue in degrees. */
export type Oklch = readonly [lightness: number, chroma: number, hue: number];
export type Rgb = readonly [red: number, green: number, blue: number];

const accent: Oklch = [0.7088, 0.1653, 259.1];
const accentLight: Oklch = [0.7512, 0.142, 253.3];
const accentDeep: Oklch = [0.5732, 0.1833, 265.22];
const accentSoft: Oklch = [0.8252, 0.0947, 264.9];

export const Palette = {
  accent,
  accentLight,
  accentDeep,
  accentSoft,
  success: [0.756, 0.2073, 147.14] as Oklch,
  plate: [0.1516, 0.0095, 285.22] as Oklch,
};

const listening = [accent, accentLight, accentSoft, accentDeep, accentSoft];
const orb = [accentLight, accentDeep, accent, accentSoft];

function cycle(colors: Oklch[], t: number, dwell: number): Oklch {
  const position = (t - Math.floor(t)) * colors.length;
  const i = Math.floor(position) % colors.length;
  const f = Math.max(0, (position - Math.floor(position) - dwell) / (1 - dwell));
  const a = colors[i] ?? accent;
  const b = colors[(i + 1) % colors.length] ?? a;
  const u = dwell > 0 ? f * f * (3 - 2 * f) : f;
  // Every hue here is within 12 degrees, so a plain blend never takes the long way around.
  return [a[0] + (b[0] - a[0]) * u, a[1] + (b[1] - a[1]) * u, a[2] + (b[2] - a[2]) * u];
}

export const listeningColor = (t: number) => cycle(listening, t, 0.6);
export const orbColor = (t: number) => cycle(orb, t, 0);

export const css = ([l, c, h]: Oklch) =>
  `oklch(${(l * 100).toFixed(2)}% ${c.toFixed(4)} ${h.toFixed(2)})`;

// OKLab to cone response, and cone response to linear Display P3.
const OKLAB_TO_LMS = [
  [1.0, 0.396338, 0.215804],
  [1.0, -0.105561, -0.063854],
  [1.0, -0.089484, -1.291486],
] as const;
const LMS_TO_P3 = [
  [3.127769, -2.257136, 0.129367],
  [-1.091009, 2.413332, -0.322323],
  [-0.026011, -0.508041, 1.534052],
] as const;

export function toDisplayP3([l, c, h]: Oklch): Rgb {
  const angle = (h * Math.PI) / 180;
  const lab = [l, c * Math.cos(angle), c * Math.sin(angle)] as const;
  const dot = (m: readonly [number, number, number], v: readonly [number, number, number]) =>
    m[0] * v[0] + m[1] * v[1] + m[2] * v[2];
  const lms = [
    dot(OKLAB_TO_LMS[0], lab) ** 3,
    dot(OKLAB_TO_LMS[1], lab) ** 3,
    dot(OKLAB_TO_LMS[2], lab) ** 3,
  ] as const;
  const channel = (row: readonly [number, number, number]) => {
    const linear = Math.min(1, Math.max(0, dot(row, lms)));
    return linear <= 0.0031308 ? 12.92 * linear : 1.055 * linear ** (1 / 2.4) - 0.055;
  };
  return [channel(LMS_TO_P3[0]), channel(LMS_TO_P3[1]), channel(LMS_TO_P3[2])];
}
