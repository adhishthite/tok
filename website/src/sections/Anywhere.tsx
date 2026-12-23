// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import { useEffect, useRef, useState } from "react";
import { drift, useFrameInView, useReducedMotion } from "../lib/frame";
import { Caret, Landed, TextWindow } from "../parts/Window";

/** Three apps, three languages, one habit. The windows hang at different depths. */
export function Anywhere() {
  const stack = useRef<HTMLDivElement>(null);
  const [seen, setSeen] = useState(false);
  const reducedMotion = useReducedMotion();

  useEffect(() => {
    const element = stack.current;
    if (!element) return;
    const observer = new IntersectionObserver(
      ([entry]) => {
        if (!entry?.isIntersecting) return;
        setSeen(true);
        observer.disconnect();
      },
      { threshold: 0.4 },
    );
    observer.observe(element);
    return () => observer.disconnect();
  }, []);

  useFrameInView(stack, () => {
    if (stack.current && !reducedMotion) {
      stack.current.style.setProperty("--drift", drift(stack.current).toFixed(4));
    }
  });

  return (
    <section className="anywhere page" aria-labelledby="anywhere-title">
      <div className="anywhere-head">
        <h2 id="anywhere-title" className="display">
          <span>Anywhere you write.</span> <span>In your language.</span>
        </h2>
        <p className="body">
          An email, a chat, a shopping list. Put your cursor in it, hold the key and talk. Tok
          understands English, Hindi, Marathi and other languages.
        </p>
      </div>

      <div ref={stack} className="stack" data-seen={seen}>
        <div className="stack-mail">
          <TextWindow title="New message">
            <p className="mail-row">To: Meera</p>
            <p className="mail-row">Draft two</p>
            <p>
              <Landed
                language="en"
                text="Thanks for the draft. The second half is strong. Can we cut the intro to one paragraph?"
              />
            </p>
          </TextWindow>
        </div>
        <div className="stack-notes">
          <TextWindow title="Notes">
            <p className="notes-title" lang="mr">
              बाजार
            </p>
            <p lang="mr">भाजी, लिंबू, कोथिंबीर</p>
            <p>
              <Landed language="mr" text="दूध, पोळ्या आणि फुलं आणायची आहेत." />
            </p>
          </TextWindow>
        </div>
        <div className="stack-chat">
          <TextWindow title="Chat">
            <p className="bubble" lang="hi">
              घर पहुँच गए?
            </p>
            <p className="reply">
              <Landed language="hi" text="हाँ, अभी पहुँचे। खाना खा लिया?" />
              <Caret />
            </p>
          </TextWindow>
        </div>
      </div>
    </section>
  );
}
