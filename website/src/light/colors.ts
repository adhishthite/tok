// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import type { Oklch } from "../hud/palette";

/** The glass of the app icon from its lit core outward. styles/tokens.css has the same values. */
export const SPECTRUM: readonly Oklch[] = [
  [0.95, 0.03, 255],
  [0.8, 0.11, 251],
  [0.7, 0.165, 256],
  [0.55, 0.21, 264],
  [0.5, 0.22, 274],
];

export const ICE: Oklch = [0.95, 0.03, 255];
export const SKY: Oklch = [0.8, 0.11, 251];
export const ELECTRIC: Oklch = [0.7, 0.165, 256];
export const COBALT: Oklch = [0.55, 0.21, 264];
export const VIOLET: Oklch = [0.5, 0.22, 274];
export const SMOKE: Oklch = [0.3, 0.06, 268];

/** 0 is the lit core, 1 is the outermost blade. */
export function spectrum(t: number): Oklch {
  const position = Math.min(0.9999, Math.max(0, t)) * (SPECTRUM.length - 1);
  const i = Math.floor(position);
  const [a = ICE, b = ICE] = [SPECTRUM[i], SPECTRUM[i + 1]];
  const f = position - i;
  return [a[0] + (b[0] - a[0]) * f, a[1] + (b[1] - a[1]) * f, a[2] + (b[2] - a[2]) * f];
}

export function blend(a: Oklch, b: Oklch, f: number): Oklch {
  return [a[0] + (b[0] - a[0]) * f, a[1] + (b[1] - a[1]) * f, a[2] + (b[2] - a[2]) * f];
}
