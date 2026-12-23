// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

export const clamp = (value: number, low = 0, high = 1) => Math.min(high, Math.max(low, value));
export const mix = (from: number, to: number, f: number) => from + (to - from) * f;
export const smooth = (t: number) => t * t * (3 - 2 * t);
