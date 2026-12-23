// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

export interface Replacement {
  wrong: string;
  right: string;
}

export interface Piece {
  text: string;
  /** What was heard, when a replacement changed it. */
  heard: string | null;
}

/** Applies Tok's `wrong => right` rules to whole words, longest first, ignoring case. */
export function applyReplacements(sentence: string, rules: Replacement[]): Piece[] {
  const table = new Map(
    rules
      .map(({ wrong, right }) => [wrong.trim().toLowerCase(), right.trim()] as const)
      .filter(([wrong, right]) => wrong && right),
  );
  if (table.size === 0) return [{ text: sentence, heard: null }];
  const pattern = [...table.keys()]
    .sort((a, b) => b.length - a.length)
    .map((key) => key.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"))
    .join("|");
  return sentence
    .split(new RegExp(`(?<![\\p{L}\\p{N}])(${pattern})(?![\\p{L}\\p{N}])`, "giu"))
    .filter(Boolean)
    .map((text) => {
      const right = table.get(text.toLowerCase());
      return { text: right ?? text, heard: right === undefined ? null : text };
    });
}
