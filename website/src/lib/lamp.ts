// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import { useEffect } from "react";
import { onFrame, useReducedMotion } from "./frame";
import { clamp } from "./math";

/**
 * One lamp lights every slab of glass on the page. It follows the pointer and the scroll position,
 * and publishes `--lamp`, the angle in degrees that rims and sheens add to their gradients.
 */
export function useLamp() {
  const reducedMotion = useReducedMotion();
  useEffect(() => {
    if (reducedMotion) return;
    let pointer = 0;
    let angle = 0;
    let stop: (() => void) | undefined;
    const target = () => pointer * 26 + Math.sin(scrollY / 700) * 22;
    const wake = () => {
      stop ??= onFrame((dt) => {
        const goal = target();
        angle += (goal - angle) * Math.min(1, dt * 7);
        if (Math.abs(goal - angle) < 0.05) {
          stop?.();
          stop = undefined;
        }
        document.documentElement.style.setProperty("--lamp", `${angle.toFixed(2)}deg`);
      });
    };
    const move = (event: PointerEvent) => {
      if (event.pointerType !== "mouse") return;
      pointer = clamp((event.clientX / innerWidth) * 2 - 1, -1, 1);
      wake();
    };
    addEventListener("pointermove", move, { passive: true });
    addEventListener("scroll", wake, { passive: true });
    return () => {
      stop?.();
      removeEventListener("pointermove", move);
      removeEventListener("scroll", wake);
    };
  }, [reducedMotion]);
}
