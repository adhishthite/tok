// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import { useEffect, useRef, useState, useSyncExternalStore } from "react";
import type { DictationDemo, Snapshot } from "../demo/dictation";
import { LANGUAGES } from "../demo/phrases";
import { PILL } from "../hud/geometry";
import { TokHud } from "../hud/hud";
import { useFrameInView, useReducedMotion } from "../lib/frame";
import { LINKS } from "../links";
import { Segments } from "../parts/Controls";
import { FnKey } from "../parts/Key";
import { Caret, Landed, TextWindow } from "../parts/Window";
import { HeroLight } from "./heroLight";
import { useHold } from "./useHold";

function hint({ phase, tooShort }: Snapshot, mac: boolean): string {
  if (phase === "listening") return "Listening. Let go when you are done.";
  if (phase === "locked") return "Hands free. Let go, then press once more to finish.";
  if (phase !== "idle") return "Writing it down.";
  if (tooShort) return "That was a tap. Keep the key down while you speak.";
  return mac ? "Hold this key, or Option on your keyboard." : "Hold this key.";
}

export function Hero({ demo }: { demo: DictationDemo }) {
  const section = useRef<HTMLElement>(null);
  const band = useRef<HTMLDivElement>(null);
  const overlay = useRef<HTMLDivElement>(null);
  const spark = useRef<HTMLDivElement>(null);
  const caret = useRef<HTMLElement>(null);
  const light = useRef<HeroLight | null>(null);
  const reducedMotion = useReducedMotion();
  const snapshot = useSyncExternalStore(demo.subscribe, demo.snapshot, demo.snapshot);
  const { down, handlers } = useHold(demo, section);
  const [mac, setMac] = useState(false);
  const { phase, entries } = snapshot;
  const latest = entries.at(-1);
  const recording = phase === "listening" || phase === "locked";

  useEffect(() => setMac(/Mac/.test(navigator.platform) && navigator.maxTouchPoints === 0), []);

  useEffect(() => {
    const element = overlay.current;
    if (!element) return;
    const zoom = innerWidth < 600 ? 1 : 1.2;
    element.style.setProperty("--bleed", `${PILL.bleed * zoom}px`);
    const hud = new TokHud(element, { zoom, reducedMotion });
    const detach = demo.attach(hud);
    return () => {
      detach();
      hud.destroy();
    };
  }, [demo, reducedMotion]);

  useEffect(() => {
    const key = band.current?.querySelector<HTMLElement>(".key");
    const host = band.current?.querySelector<HTMLElement>(".hero-light");
    if (!key || !host) return;
    const scene = new HeroLight(host, key, demo);
    light.current = scene;
    return () => {
      light.current = null;
      scene.destroy();
    };
  }, [demo]);

  // The result leaves the key as one capsule of light and becomes the caret.
  useEffect(() => {
    const key = band.current?.querySelector(".key")?.getBoundingClientRect();
    const end = caret.current?.getBoundingClientRect();
    const box = section.current?.getBoundingClientRect();
    if (phase !== "landing" || reducedMotion || !key || !end || !box) return;
    const at = (x: number, y: number, w: number, h: number) =>
      `translate(${x - box.left}px, ${y - box.top}px) translate(-50%, -50%) scale(${w / 20}, ${h / 60})`;
    const [x, y] = [key.left + key.width / 2, key.top + key.height / 2];
    const [toX, toY] = [end.left + end.width / 2, end.top + end.height / 2];
    spark.current?.animate(
      [
        { opacity: 0, transform: at(x, y, 20, 40), easing: "ease-in" },
        { opacity: 1, transform: at(x, y - 90, 16, 74), offset: 0.3, easing: "ease-in-out" },
        { opacity: 1, transform: at(toX, toY, 3, end.height) },
      ],
      { duration: 380, fill: "none" },
    );
  }, [phase, reducedMotion]);

  useFrameInView(section, (dt, now) => {
    light.current?.frame(dt, now, reducedMotion);
    if (reducedMotion) return;
    section.current?.style.setProperty("--scroll", `${Math.max(0, scrollY)}px`);
  });

  return (
    <section ref={section} id="top" className="hero" data-phase={phase}>
      <div className="hero-grid page">
        <div className="hero-copy">
          <h1 className="hero-title">
            <span data-line="hold">Hold a key.</span> <span data-line="speak">Speak.</span>{" "}
            <span data-line="release">Release to paste.</span>
          </h1>
          <p className="lede">
            Tok turns your voice into text anywhere you write on your Mac. In English, Hindi,
            Marathi and more.
          </p>
          <div className="actions">
            <a href={LINKS.download} className="button">
              Download Tok
            </a>
            <a href={LINKS.source} className="link">
              View source
            </a>
          </div>
          <p className="fine">
            Works with your own Gemini API key.
            <br />
            For macOS 26 or later, on Apple silicon.
          </p>
        </div>

        <div className="hero-window">
          <TextWindow title="Untitled">
            <p>
              {entries.map((entry) => (
                <Landed key={entry.id} text={entry.text} language={entry.language} />
              ))}
              <Caret ref={caret} />
              {entries.length === 0 && <span className="ghost">Your words land here.</span>}
            </p>
          </TextWindow>
          <div ref={overlay} className="hero-overlay" aria-hidden="true" />
        </div>
      </div>

      <div ref={band} className="hero-band">
        <div className="hero-light" aria-hidden="true" />
        <FnKey
          down={down}
          lit={recording}
          aria-label="fn key: hold to dictate"
          aria-describedby="hero-hint"
          {...handlers}
        />
      </div>

      <div className="hero-controls page">
        <p id="hero-hint" className="hero-hint" role="status">
          {latest && phase === "idle" && <span className="sr-only">Pasted: {latest.text} </span>}
          {hint(snapshot, mac)}
        </p>
        <Segments
          legend="Demo language"
          name="language"
          value={snapshot.language}
          options={LANGUAGES.map(({ code, name }) => ({ value: code, label: name, lang: code }))}
          onChange={(code) => demo.setLanguage(code)}
        />
        <p className="fine hero-note">Just a demo. This page never uses your microphone.</p>
      </div>
      <div ref={spark} className="spark" aria-hidden="true" />
    </section>
  );
}
