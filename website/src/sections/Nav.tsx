// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import { LINKS } from "../links";

export function Nav() {
  return (
    <header className="nav">
      <a href="#top" className="nav-brand">
        <img src="/favicon.svg" alt="" width="30" height="30" />
        Tok
      </a>
      <nav aria-label="Main">
        <a href="#how">How it works</a>
        <a href="#privacy">Privacy</a>
        <a href="#setup">Setup</a>
        <a href={LINKS.source}>Source</a>
        <a href={LINKS.download} className="nav-download">
          Download
        </a>
      </nav>
    </header>
  );
}
