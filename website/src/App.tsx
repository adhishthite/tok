// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import { useState } from "react";
import { DictationDemo } from "./demo/dictation";
import { useLamp } from "./lib/lamp";
import { Anywhere } from "./sections/Anywhere";
import { Finale } from "./sections/Finale";
import { Hero } from "./sections/Hero";
import { Journey } from "./sections/Journey";
import { Nav } from "./sections/Nav";
import { Privacy } from "./sections/Privacy";
import { Setup } from "./sections/Setup";
import { Vocabulary } from "./sections/Vocabulary";

export function App() {
  const [demo] = useState(() => new DictationDemo());
  useLamp();
  return (
    <>
      <a href="#main" className="skip-link">
        Skip to content
      </a>
      <Nav />
      <main id="main">
        <Hero demo={demo} />
        <Journey demo={demo} />
        <Anywhere />
        <Vocabulary />
        <Privacy />
        <Setup />
        <Finale />
      </main>
    </>
  );
}
