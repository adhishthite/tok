// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import { type RefObject, useEffect, useState } from "react";
import type { DictationDemo } from "../demo/dictation";

/**
 * Press handlers for the demo key. Option on the visitor's own keyboard works too, but only while
 * `scope` is on screen.
 */
export function useHold(demo: DictationDemo, scope: RefObject<HTMLElement | null>) {
  const [down, setDown] = useState(false);
  const press = () => {
    setDown(true);
    demo.keyDown();
  };
  const release = () => {
    setDown(false);
    demo.keyUp();
  };

  useEffect(() => {
    let held = false;
    const start = (event: KeyboardEvent) => {
      if (event.key === "Alt" && !event.repeat && !event.ctrlKey && !event.metaKey) {
        const rect = scope.current?.getBoundingClientRect();
        if (!rect || rect.bottom < innerHeight * 0.3) return;
        held = true;
        setDown(true);
        demo.keyDown();
      } else if (held && event.key !== "Alt") {
        // Option became part of another shortcut, so this was never a dictation.
        held = false;
        setDown(false);
        demo.abandon();
      }
    };
    const end = (event?: KeyboardEvent) => {
      if (!held || (event && event.key !== "Alt")) return;
      event?.preventDefault();
      held = false;
      setDown(false);
      demo.keyUp();
    };
    const blur = () => end();
    addEventListener("keydown", start);
    addEventListener("keyup", end);
    addEventListener("blur", blur);
    return () => {
      removeEventListener("keydown", start);
      removeEventListener("keyup", end);
      removeEventListener("blur", blur);
    };
  }, [demo, scope]);

  const isPress = (key: string) => key === " " || key === "Enter";
  return {
    down,
    handlers: {
      onContextMenu: (event: React.MouseEvent) => event.preventDefault(),
      onPointerDown: (event: React.PointerEvent) => {
        if (event.button !== 0) return;
        event.currentTarget.setPointerCapture(event.pointerId);
        press();
      },
      onPointerUp: release,
      onPointerCancel: release,
      onKeyDown: (event: React.KeyboardEvent) => {
        if (!isPress(event.key)) return;
        event.preventDefault();
        if (!event.repeat) press();
      },
      onKeyUp: (event: React.KeyboardEvent) => {
        if (!isPress(event.key)) return;
        event.preventDefault();
        release();
      },
      onBlur: () => down && release(),
      onClick: (event: React.MouseEvent) => {
        // Assistive technology sends no pointer or key events: one press starts, one stops.
        if (event.detail === 0) demo.activate();
      },
    },
  };
}
