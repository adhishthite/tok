// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import { useEffect, useRef, useState } from "react";
import { PILL } from "../hud/geometry";
import { TokHud } from "../hud/hud";
import { drift, useFrameInView, useReducedMotion } from "../lib/frame";
import { levelAt, speak, speechLength } from "../light/voice";
import { LINKS } from "../links";
import { Switch } from "../parts/Controls";

const SPOKEN = "The offer is ready. Please keep it between us.";
const WORDS = speak(SPOKEN);

const PROMISES = [
  {
    title: "Your voice is not recorded",
    text: "Tok sends audio to Gemini to turn it into text. It never saves a recording.",
  },
  {
    title: "Your key, your account",
    text: "You use your own Gemini API key. It lives in macOS Keychain and goes only to Google.",
  },
  {
    title: "Your history stays on your Mac",
    text: "So do your Stats. Keep them, clear them, or turn them off.",
  },
  {
    title: "Extras ask first",
    text: "Polish and vocabulary suggestions send text to Gemini again, so they wait until you use them.",
  },
];

export function Privacy() {
  const screen = useRef<HTMLDivElement>(null);
  const host = useRef<HTMLDivElement>(null);
  const hud = useRef<TokHud | null>(null);
  const clock = useRef(0);
  const [hidden, setHidden] = useState(false);
  const [history, setHistory] = useState(true);
  const reducedMotion = useReducedMotion();

  useEffect(() => {
    const element = host.current;
    if (!element) return;
    const zoom = () => (innerWidth < 600 ? 0.86 : 1.25);
    const overlay = new TokHud(element, { zoom: zoom(), reducedMotion });
    overlay.showListening();
    overlay.setText(SPOKEN);
    hud.current = overlay;
    const resize = new ResizeObserver(() => {
      overlay.configure({ zoom: zoom() });
      element.style.setProperty("--bleed", `${PILL.bleed * zoom()}px`);
    });
    resize.observe(element);
    return () => {
      resize.disconnect();
      overlay.destroy();
      hud.current = null;
    };
  }, [reducedMotion]);

  useEffect(() => {
    hud.current?.configure({ hideWords: hidden });
    hud.current?.setText(SPOKEN);
  }, [hidden]);

  useFrameInView(screen, (dt) => {
    if (reducedMotion) return;
    clock.current = (clock.current + dt) % (speechLength(WORDS) + 0.6);
    hud.current?.setLevel(levelAt(WORDS, clock.current) * 0.7);
    if (screen.current) {
      screen.current.style.setProperty("--drift", drift(screen.current).toFixed(4));
    }
  });

  return (
    <section id="privacy" className="privacy page" aria-labelledby="privacy-title">
      <div className="privacy-head">
        <h2 id="privacy-title" className="display">
          Private by design.
        </h2>
        <p className="body">
          Your words go straight from your Mac to Gemini and back. There is no Tok account and no
          Tok server in between.
        </p>
      </div>

      <div className="privacy-grid">
        <div ref={screen} className="slab shared">
          <div ref={host} className="shared-overlay" aria-hidden="true" />
          <div className="shared-history" data-on={history} aria-hidden="true">
            <p>History</p>
            <ul>
              <li>Move the review to Thursday at 4 pm.</li>
              <li lang="hi">कल सुबह 10 बजे मिलते हैं।</li>
              <li>Lunch at one? I will bring the notes.</li>
            </ul>
            <span>Nothing saved</span>
          </div>
          <div className="shared-controls">
            <Switch checked={hidden} onChange={setHidden}>
              Hide my words while I share my screen
            </Switch>
            <Switch checked={history} onChange={setHistory}>
              Keep a history on this Mac
            </Switch>
          </div>
        </div>

        <ul className="promises">
          {PROMISES.map(({ title, text }) => (
            <li key={title}>
              <h3>{title}</h3>
              <p>{text}</p>
            </li>
          ))}
        </ul>
      </div>

      <p className="fine privacy-note">
        Google may use prompts and responses from Free tier keys to improve its products. It does
        not do that with Paid tier keys.{" "}
        <a href={LINKS.privacy} className="link">
          Read the full privacy document
        </a>
      </p>
    </section>
  );
}
