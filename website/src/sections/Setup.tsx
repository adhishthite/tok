// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import type { ReactNode } from "react";
import { LINKS } from "../links";

const STEPS: { title: string; text: ReactNode }[] = [
  { title: "Drag Tok into Applications", text: "Then open it. Setup walks you through the rest." },
  {
    title: "Say yes to three permissions",
    text: "Tok needs to hear you, notice the key, and paste for you.",
  },
  {
    title: "Add your Gemini API key",
    text: (
      <>
        <a href={LINKS.apiKey} className="link">
          Get one from Google AI Studio
        </a>
        . Tok keeps it in macOS Keychain.
      </>
    ),
  },
  {
    title: "Pick your key",
    text: "Fn is the default. If you keep it, set “Press Globe key to” to “Do Nothing” in Keyboard settings.",
  },
];

const EXTRAS = [
  {
    term: "Go hands free",
    text: "Got a long thought? Keep holding and Tok locks, so you can let go and keep talking.",
  },
  {
    term: "Find it again",
    text: "Search your History for that thing you said last week, and copy it.",
  },
  {
    term: "See it add up",
    text: "Stats shows your words, your streaks and an estimate of the time you saved.",
  },
];

export function Setup() {
  return (
    <section id="setup" className="setup page" aria-labelledby="setup-title">
      <div>
        <h2 id="setup-title" className="display">
          Set it up once.
        </h2>
        <ol className="setup-steps">
          {STEPS.map(({ title, text }) => (
            <li key={title}>
              <h3>{title}</h3>
              <p>{text}</p>
            </li>
          ))}
        </ol>
      </div>
      <div className="setup-details">
        <h2 className="title">Then make it yours</h2>
        <dl>
          {EXTRAS.map(({ term, text }) => (
            <div key={term}>
              <dt>{term}</dt>
              <dd>{text}</dd>
            </div>
          ))}
        </dl>
      </div>
    </section>
  );
}
