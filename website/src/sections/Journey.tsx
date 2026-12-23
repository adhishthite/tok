// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import { useEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import type { DictationDemo } from "../demo/dictation";
import { language } from "../demo/phrases";
import { JourneyStage } from "../journey/stage";
import { type JourneyFrame, journeyAt, STEPS, stepStart } from "../journey/timeline";
import { pinProgress, useFrameInView, useReducedMotion } from "../lib/frame";
import { speak } from "../light/voice";
import { KeyCap } from "../parts/Key";
import { Caret, Clipboard, Landed, TextWindow } from "../parts/Window";

const CLIPBOARD_NOTES = {
  yours: "On your clipboard",
  transcript: "On your clipboard, for a moment",
  restored: "Back on your clipboard",
} as const;

/** The parts of a frame that change text. React renders only when one of these changes. */
interface Copy {
  index: number;
  pasted: boolean;
  settled: boolean;
  stalled: boolean;
  backupOpen: boolean;
  clipboard: JourneyFrame["clipboard"];
}

function copyOf(frame: JourneyFrame): Copy {
  const { index, pasted, settled, backupOpen, clipboard, stalled } = frame;
  return { index, pasted, settled, backupOpen, clipboard, stalled };
}

export function Journey({ demo }: { demo: DictationDemo }) {
  const section = useRef<HTMLDivElement>(null);
  const root = useRef<HTMLDivElement>(null);
  const stage = useRef<JourneyStage | null>(null);
  const rail = useRef<HTMLOListElement>(null);
  const [copy, setCopy] = useState<Copy>(() => copyOf(journeyAt(0)));
  const reducedMotion = useReducedMotion();
  const snapshot = useSyncExternalStore(demo.subscribe, demo.snapshot, demo.snapshot);
  const { greeting, phrases, code } = language(snapshot.language);
  const phrase = phrases[0];
  const words = useMemo(() => speak(phrase), [phrase]);

  useEffect(() => {
    const element = root.current;
    if (!element) return;
    const find = (name: string) => {
      const part = element.querySelector<HTMLElement>(`[data-part="${name}"]`);
      if (!part) throw new Error(`The journey stage has no ${name}`);
      return part;
    };
    const built = new JourneyStage(
      {
        stage: element,
        light: find("light"),
        world: find("world"),
        key: find("key"),
        overlay: find("overlay"),
        routes: find("routes"),
        text: find("text"),
        spark: find("spark"),
      },
      reducedMotion,
    );
    stage.current = built;
    return () => {
      stage.current = null;
      built.destroy();
    };
  }, [reducedMotion]);

  useFrameInView(section, (dt, now) => {
    if (!section.current) return;
    const frame = journeyAt(pinProgress(section.current));
    stage.current?.frame(frame, words, dt, now);
    for (const [i, item] of [...(rail.current?.children ?? [])].entries()) {
      const fill = i < frame.index ? 1 : i > frame.index ? 0 : frame.local;
      (item as HTMLElement).style.setProperty("--fill", fill.toFixed(3));
    }
    const next = copyOf(frame);
    const keys = Object.keys(next) as (keyof Copy)[];
    if (keys.some((key) => next[key] !== copy[key])) setCopy(next);
  });

  const goTo = (index: number) => {
    const element = section.current;
    const step = STEPS[index];
    if (!element || !step) return;
    const top = element.getBoundingClientRect().top + scrollY;
    const p = stepStart(index) + step.length * step.rest;
    scrollTo({ top: top + p * (element.offsetHeight - innerHeight) });
  };

  return (
    <section id="how" className="journey" aria-labelledby="journey-title">
      <div className="page journey-intro">
        <h2 id="journey-title" className="display">
          From your voice to your cursor.
        </h2>
      </div>

      <div ref={section} className="journey-track">
        <div ref={root} className="journey-stage">
          <div data-part="light" className="journey-light" aria-hidden="true" />

          <div data-part="world" className="journey-world" aria-hidden="true">
            <div data-part="key" className="key">
              <KeyCap />
            </div>
            <div data-part="overlay" className="journey-overlay" />
            <div data-part="routes" className="routes">
              <p className="route route-first" data-lost={copy.settled}>
                <b>First try</b>
                <span>{copy.stalled ? "Stalled" : "On its way"}</span>
              </p>
              <p className="route route-backup" data-open={copy.backupOpen}>
                <b>Second try</b>
                <span>{copy.settled ? "Got it" : "On its way"}</span>
              </p>
            </div>
            <div data-part="text" className="journey-text">
              <TextWindow
                title="Reply"
                footer={
                  <Clipboard
                    note={CLIPBOARD_NOTES[copy.clipboard]}
                    content={
                      copy.clipboard === "transcript" ? "Your dictation" : "Gate 14, boards 6:40 pm"
                    }
                  />
                }
              >
                <p lang={code}>{greeting}</p>
                <p>
                  {copy.pasted && <Landed text={phrase} language={code} />}
                  <Caret />
                </p>
              </TextWindow>
            </div>
          </div>
          <div data-part="spark" className="spark" aria-hidden="true" />

          <div className="page journey-caption">
            <ol className="captions">
              {STEPS.map(({ id, title, text }, i) => (
                <li key={id} data-active={i === copy.index} data-past={i < copy.index}>
                  <h3>{title}</h3>
                  <p>{text}</p>
                </li>
              ))}
            </ol>
          </div>

          <ol ref={rail} className="page rail">
            {STEPS.map(({ id, name }, i) => (
              <li key={id}>
                <button
                  type="button"
                  aria-label={`Go to ${name}`}
                  aria-current={i === copy.index ? "step" : undefined}
                  onClick={() => goTo(i)}
                >
                  <i aria-hidden="true" />
                  <span aria-hidden="true">{name}</span>
                </button>
              </li>
            ))}
          </ol>
        </div>
      </div>
    </section>
  );
}
