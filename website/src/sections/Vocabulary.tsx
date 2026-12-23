// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import { useState } from "react";
import { applyReplacements, type Replacement } from "../demo/vocabulary";

interface Rule extends Replacement {
  id: string;
}

const INITIAL: Rule[] = [
  { id: "a name", wrong: "shiv on", right: "Siobhan" },
  { id: "a word", wrong: "oh ma kasey", right: "omakase" },
  { id: "another name", wrong: "win", right: "Nguyen" },
];
const HEARD = "Ask shiv on to book the oh ma kasey place for Dr. win on Friday.";

export function Vocabulary() {
  const [rules, setRules] = useState(INITIAL);
  const pieces = applyReplacements(HEARD, rules);
  const edit = (id: string, change: Partial<Replacement>) =>
    setRules((all) => all.map((rule) => (rule.id === id ? { ...rule, ...change } : rule)));

  return (
    <section className="vocabulary page" aria-labelledby="vocabulary-title">
      <p className="vocabulary-line" aria-live="polite">
        {pieces.map(({ text, heard }, i) =>
          heard === null ? (
            <span key={`${i}-${text}`}>{text}</span>
          ) : (
            <span key={`${i}-${text}`} className="corrected">
              <s>
                <span className="sr-only">Heard as </span>
                {heard}
              </s>
              <b>{text}</b>
            </span>
          ),
        )}
      </p>

      <div className="vocabulary-side">
        <h2 id="vocabulary-title" className="display">
          Teach it your words.
        </h2>
        <p className="body">
          Your friend’s name. The word nobody spells right. Add it once and Tok writes it your way.
          Go on, change one.
        </p>
        <fieldset className="slab rules">
          <legend className="sr-only">Your words. Edit either side.</legend>
          {rules.map(({ id, wrong, right }) => (
            <div key={id} className="rule">
              <input
                aria-label={`Sounds like, for ${id}`}
                value={wrong}
                spellCheck={false}
                autoComplete="off"
                onChange={(event) => edit(id, { wrong: event.target.value })}
              />
              <svg viewBox="0 0 20 12" fill="none" aria-hidden="true">
                <path d="M1 6h17M13 1l5 5-5 5" />
              </svg>
              <input
                aria-label={`Write as, for ${id}`}
                value={right}
                spellCheck={false}
                autoComplete="off"
                onChange={(event) => edit(id, { right: event.target.value })}
              />
            </div>
          ))}
        </fieldset>
        <p className="body vocabulary-polish">
          Want tidier punctuation, numbers and lists too? Turn on Polish, and Tok gives each
          dictation a second look before it pastes.
        </p>
      </div>
    </section>
  );
}
