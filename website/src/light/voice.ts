// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

/** Tok sends the microphone in chunks this long. One capsule of light on this page is one chunk. */
export const CHUNK_SECONDS = 0.1;

export interface SpokenWord {
  text: string;
  start: number;
  end: number;
}

export function speak(phrase: string, lead = 0.3): SpokenWord[] {
  let clock = lead;
  return phrase.split(" ").map((text) => {
    const start = clock;
    const end = start + 0.17 + Math.min(text.length, 9) * 0.035;
    clock = end + (/[.,?।]$/.test(text) ? 0.22 : 0.05);
    return { text, start, end };
  });
}

export function speechLength(words: SpokenWord[]): number {
  return words.at(-1)?.end ?? 0;
}

/** Voice level from 0 to 1. The same time always gives the same level, so scenes can look back. */
export function levelAt(words: SpokenWord[], time: number): number {
  const word = words.find(({ start, end }) => time >= start && time < end);
  if (!word) return 0.03;
  const along = (time - word.start) / (word.end - word.start);
  const envelope = Math.sin(Math.PI * Math.min(1, along * 0.86 + 0.12)) ** 0.6;
  const syllables = 0.5 + 0.32 * Math.sin(time * 23.7) + 0.18 * Math.sin(time * 41.3 + 1);
  return Math.min(1, 0.16 + envelope * syllables * 0.95);
}

export function wordsBy(words: SpokenWord[], time: number): string {
  return words
    .filter(({ start }) => time >= start + 0.1)
    .map(({ text }) => text)
    .join(" ");
}
