// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import { useRef } from "react";
import { drift, useFrameInView, useReducedMotion } from "../lib/frame";
import { LINKS } from "../links";

export function Finale() {
  const section = useRef<HTMLElement>(null);
  const reducedMotion = useReducedMotion();
  useFrameInView(section, () => {
    if (section.current && !reducedMotion) {
      section.current.style.setProperty("--drift", drift(section.current).toFixed(4));
    }
  });

  return (
    <section ref={section} className="finale" aria-labelledby="finale-title">
      <div className="finale-light" aria-hidden="true" />
      <img src="/tok-icon.png" alt="" width="512" height="512" className="finale-icon" />
      <h2 id="finale-title" className="display">
        Say it instead.
      </h2>
      <div className="actions">
        <a href={LINKS.download} className="button">
          Download Tok
        </a>
        <a href={LINKS.releases} className="link">
          Read the release notes
        </a>
      </div>
      <footer className="page footer">
        <p>
          Tok is independent software and not a Google product. Copyright 2026 Adhish Thite. Open
          source under Apache-2.0.
        </p>
        <nav aria-label="Footer">
          <a href={LINKS.source} className="link">
            Source code
          </a>
          <a href={LINKS.releases} className="link">
            Releases
          </a>
          <a href={LINKS.privacy} className="link">
            Privacy
          </a>
        </nav>
      </footer>
    </section>
  );
}
