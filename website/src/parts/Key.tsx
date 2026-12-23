// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import type { ComponentProps } from "react";

interface Props extends ComponentProps<"button"> {
  down: boolean;
  /** The key is recording, so light leaks out around it. */
  lit: boolean;
}

/** Tok's default shortcut, cut from the same glass as the app icon. */
export function FnKey({ down, lit, ...button }: Props) {
  return (
    <button type="button" className="key" data-down={down} data-lit={lit} {...button}>
      <KeyCap />
    </button>
  );
}

export function KeyCap() {
  return (
    <span className="key-body" aria-hidden="true">
      <span className="key-face">
        <span className="key-legend">fn</span>
        <svg className="key-globe" viewBox="0 0 24 24" fill="none" aria-hidden="true">
          <circle cx="12" cy="12" r="9.5" />
          <ellipse cx="12" cy="12" rx="4.2" ry="9.5" />
          <path d="M2.5 12h19M4.2 6.8h15.6M4.2 17.2h15.6" />
        </svg>
      </span>
    </span>
  );
}
