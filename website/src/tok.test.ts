// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import { describe, expect, test } from "bun:test";
import { applyReplacements } from "./demo/vocabulary";
import { hudGeometry, PILL } from "./hud/geometry";
import { Palette, toDisplayP3 } from "./hud/palette";
import { Spring } from "./hud/spring";
import { journeyAt, STEPS, stepStart } from "./journey/timeline";

describe("overlay geometry", () => {
  test("blooms from 88 percent and rests at the app's pill size", () => {
    expect(hudGeometry(740, 0, 330).width).toBeCloseTo(330 * 0.88);
    const g = hudGeometry(740, 1, 330);
    expect(g.width).toBeCloseTo(330);
    expect(g.height).toBeCloseTo(52);
    expect(g.radius).toBeCloseTo(26);
    expect(g.x).toBeCloseTo(205);
  });

  test("the widest pill keeps its full bleed, so its glow is never cut", () => {
    const bounds = PILL.maxWidth + PILL.bleed * 2;
    const g = hudGeometry(bounds, 1, 9999);
    expect(g.x).toBeGreaterThanOrEqual(PILL.bleed);
    expect(g.y).toBeGreaterThanOrEqual(PILL.bleed);
  });
});

test("OKLCH palette matches the Display P3 values in HUDRenderer.swift", () => {
  const swift = {
    accent: [0.43, 0.62, 1],
    accentLight: [0.48, 0.69, 1],
    accentDeep: [0.3, 0.43, 0.86],
    accentSoft: [0.68, 0.77, 1],
    plate: [0.043, 0.043, 0.059],
  };
  for (const [name, expected] of Object.entries(swift)) {
    const actual = toDisplayP3(Palette[name as keyof typeof swift]);
    actual.forEach((channel, i) => {
      expect(Math.abs(channel - (expected[i] ?? 0))).toBeLessThan(1 / 255);
    });
  }
});

test("springs settle exactly on their target", () => {
  const spring = new Spring({ stiffness: 420, dampingRatio: 0.55 });
  spring.target = 1;
  for (let i = 0; i < 240; i++) spring.step(1 / 60);
  expect(spring.settled).toBe(true);
  expect(spring.value).toBe(1);
});

describe("vocabulary", () => {
  test("replaces whole phrases, longest first, ignoring case", () => {
    const rules = [
      { wrong: "cube", right: "K" },
      { wrong: "cube control", right: "kubectl" },
      { wrong: "", right: "x" },
      { wrong: "unfinished", right: " " },
    ];
    const text = applyReplacements("Cube control, cubed cube.", rules)
      .map((piece) => piece.text)
      .join("");
    expect(text).toBe("kubectl, cubed K.");
  });

  test("treats special characters literally and keeps what was heard", () => {
    const rules = [{ wrong: "c++ (new)", right: "C++26" }];
    expect(applyReplacements("use c++ (new) now", rules)[1]).toEqual({
      text: "C++26",
      heard: "c++ (new)",
    });
  });
});

describe("journey", () => {
  /** What a visitor can see, without the scroll position itself. */
  const visible = (p: number) => {
    const { step, index, local, ...rest } = journeyAt(p);
    return rest;
  };
  const at = (index: number, local: number) =>
    stepStart(index) + (STEPS[index]?.length ?? 0) * local;

  test("steps cover the whole track", () => {
    expect(stepStart(STEPS.length)).toBeCloseTo(1);
    expect(STEPS.map((_, i) => journeyAt(at(i, 0.5)).step)).toEqual(STEPS.map(({ id }) => id));
  });

  test("something visible changes in every tenth of every step up to its rest point", () => {
    STEPS.forEach(({ rest }, index) => {
      for (let local = 0.1; local + 0.3 < rest; local += 0.1) {
        expect(visible(at(index, local))).not.toEqual(visible(at(index, local + 0.3)));
      }
    });
  });

  test("each step ends in a different state", () => {
    const ends = STEPS.map(({ rest }, index) => JSON.stringify(visible(at(index, rest))));
    expect(new Set(ends).size).toBe(STEPS.length);
  });

  test("the key, the overlay and the text follow the order of a real turn", () => {
    expect(journeyAt(0)).toMatchObject({ keyDown: false, overlay: "hidden" });
    expect(journeyAt(at(0, 0.9))).toMatchObject({ keyDown: true, overlay: "listening" });
    expect(journeyAt(at(1, 0.9))).toMatchObject({ flowing: true, spoken: 1 });
    expect(journeyAt(at(2, 0.9))).toMatchObject({ keyDown: false, overlay: "finishing", calm: 1 });
    expect(journeyAt(at(3, 0.5))).toMatchObject({ backup: 0, settled: false, stalled: true });
    expect(journeyAt(at(3, 0.9))).toMatchObject({ backup: 1, settled: true });
    expect(journeyAt(at(3, 0.9)).first).toBeLessThan(0.5);
    expect(journeyAt(1)).toMatchObject({ pasted: true, overlay: "done", clipboard: "restored" });
  });
});

test("the favicon is the app icon", async () => {
  const source = Bun.file(new URL("../../Resources/TokIcon.svg", import.meta.url));
  const favicon = Bun.file(new URL("../public/favicon.svg", import.meta.url));
  expect(await favicon.text()).toBe(await source.text());
});
