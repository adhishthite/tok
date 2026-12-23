// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

/** Port of `HUDGeometry` in Sources/HUD/HUDGeometry.swift: the Bloom entrance, on a display without a notch. */

/**
 * `bleed` is clear space around the pill, wide enough for its glow to fade to nothing before it
 * reaches the edge of the canvas.
 */
export const PILL = { minWidth: 330, maxWidth: 520, height: 52, bleed: 110 } as const;

/** From `FloatingHUD.show`: a light bounce on the way in. */
export const BLOOM_DAMPING = 0.8;

export interface Size {
  width: number;
  height: number;
}

export interface HudGeometry {
  x: number;
  y: number;
  width: number;
  height: number;
  radius: number;
  /** Opacity of the whole overlay. */
  surface: number;
}

export function hudGeometry(boundsWidth: number, presence: number, width: number): HudGeometry {
  const p = Math.max(0, presence);
  const scale = 0.88 + 0.12 * p;
  const span = Math.min(width, PILL.maxWidth) * scale;
  const height = PILL.height * scale;
  return {
    x: (boundsWidth - span) / 2,
    y: PILL.bleed,
    width: span,
    height,
    radius: height / 2,
    surface: Math.min(1, p / 0.65),
  };
}
