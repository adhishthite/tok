// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import { type RefObject, useEffect, useRef, useSyncExternalStore } from "react";
import { clamp } from "./math";

type FrameCallback = (dt: number, now: number) => void;

const callbacks = new Set<FrameCallback>();
let request = 0;
let last = 0;

function loop(now: number) {
  const dt = Math.min(0.05, Math.max(0, (now - last) / 1000));
  last = now;
  for (const callback of [...callbacks]) callback(dt, now / 1000);
  request = callbacks.size > 0 ? requestAnimationFrame(loop) : 0;
}

/** One shared animation loop. It stops when nothing is subscribed. */
export function onFrame(callback: FrameCallback): () => void {
  callbacks.add(callback);
  if (!request) {
    last = performance.now();
    request = requestAnimationFrame(loop);
  }
  return () => {
    callbacks.delete(callback);
  };
}

/** Runs a callback every frame, only while the element is near the viewport. */
export function useFrameInView(ref: RefObject<HTMLElement | null>, callback: FrameCallback) {
  const latest = useRef(callback);
  useEffect(() => {
    latest.current = callback;
  });
  useEffect(() => {
    const element = ref.current;
    if (!element) return;
    let stop: (() => void) | undefined;
    const observer = new IntersectionObserver(
      ([entry]) => {
        stop?.();
        stop = entry?.isIntersecting ? onFrame((dt, now) => latest.current(dt, now)) : undefined;
      },
      { rootMargin: "10% 0px" },
    );
    observer.observe(element);
    return () => {
      observer.disconnect();
      stop?.();
    };
  }, [ref]);
}

const REDUCED = "(prefers-reduced-motion: reduce)";

export function useReducedMotion(): boolean {
  return useSyncExternalStore(
    (notify) => {
      const query = matchMedia(REDUCED);
      query.addEventListener("change", notify);
      return () => query.removeEventListener("change", notify);
    },
    () => matchMedia(REDUCED).matches,
    () => false,
  );
}

/** Progress through a tall section with a sticky child: 0 when it pins, 1 when it releases. */
export function pinProgress(element: HTMLElement): number {
  const rect = element.getBoundingClientRect();
  return clamp(-rect.top / Math.max(1, rect.height - innerHeight));
}

/** How far an element's center is from the middle of the screen: -1 below, 0 centered, 1 above. */
export function drift(element: HTMLElement): number {
  const rect = element.getBoundingClientRect();
  const offset = innerHeight / 2 - (rect.top + rect.height / 2);
  return clamp(offset / ((innerHeight + rect.height) / 2), -1, 1);
}
