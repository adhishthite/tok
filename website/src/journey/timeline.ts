// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import { clamp } from "../lib/math";

export const STEPS = [
  {
    id: "down",
    length: 0.17,
    /** Where a click on the step lands. */
    rest: 0.92,
    name: "Hold",
    title: "Hold the key.",
    text: "A small overlay opens and Tok starts to listen. Your cursor stays exactly where it was.",
  },
  {
    id: "speak",
    length: 0.25,
    rest: 0.94,
    name: "Speak",
    title: "Say it.",
    text: "Talk the way you normally do. Your words appear as you go, so you know Tok heard you.",
  },
  {
    id: "up",
    length: 0.18,
    rest: 0.86,
    name: "Let go",
    title: "Let go.",
    text: "Tok catches your last word before it stops listening, even if you let go a little early.",
  },
  {
    id: "stall",
    length: 0.22,
    rest: 0.95,
    name: "Slow connection",
    title: "Bad Wi-Fi?",
    text: "If the connection stalls, Tok tries another route by itself. The first answer wins, so your text arrives once.",
  },
  {
    id: "paste",
    length: 0.18,
    rest: 0.97,
    name: "Paste",
    title: "There it is.",
    text: "Your text lands at the cursor, ready for the next sentence. Whatever you copied earlier goes back on your clipboard.",
  },
] as const;

export type StepId = (typeof STEPS)[number]["id"];

/** How far along its route the first attempt gets before it stalls. */
const STALL_AT = 0.44;

export interface JourneyFrame {
  step: StepId;
  index: number;
  /** Progress through the current step. */
  local: number;
  keyDown: boolean;
  /** Sound is flowing out of the key. */
  flowing: boolean;
  /** Fraction of the sentence spoken so far. */
  spoken: number;
  overlay: "hidden" | "listening" | "finishing" | "done";
  /** The last word crossing to the overlay as the room goes quiet. */
  calm: number;
  first: number;
  stalled: boolean;
  backupOpen: boolean;
  backup: number;
  settled: boolean;
  /** Progress of the result from the settle point to the cursor. */
  flight: number;
  pasted: boolean;
  clipboard: "yours" | "transcript" | "restored";
}

const span = (value: number, from: number, to: number) => clamp((value - from) / (to - from));

export function stepStart(index: number): number {
  return STEPS.slice(0, index).reduce((sum, { length }) => sum + length, 0);
}

/** Everything on the stage is a function of scroll position, so it plays the same in both directions. */
export function journeyAt(progress: number): JourneyFrame {
  const p = clamp(progress);
  let index = STEPS.length - 1;
  while (index > 0 && p < stepStart(index)) index -= 1;
  const current = STEPS[index] ?? STEPS[0];
  const local = span(p, stepStart(index), stepStart(index) + current.length);
  /** Progress through a step: 0 before it, 1 after it. */
  const within = (at: number) => (at < index ? 1 : at > index ? 0 : local);
  const [down, speak, up, stall, paste] = [within(0), within(1), within(2), within(3), within(4)];
  const keyDown = down >= 0.34 && up < 0.1;
  const pasted = paste >= 0.42;
  return {
    step: current.id,
    index,
    local,
    keyDown,
    flowing: keyDown && down >= 0.7,
    spoken: span(speak, 0.06, 0.86),
    overlay: pasted ? "done" : up >= 0.1 ? "finishing" : down >= 0.5 ? "listening" : "hidden",
    calm: span(up, 0.14, 0.78),
    first: span(stall, 0.02, 0.22) * STALL_AT,
    stalled: stall >= 0.26,
    backupOpen: stall >= 0.44,
    backup: span(stall, 0.5, 0.82),
    settled: stall >= 0.82,
    flight: span(paste, 0.08, 0.42),
    pasted,
    clipboard: paste >= 0.72 ? "restored" : paste >= 0.24 ? "transcript" : "yours",
  };
}
