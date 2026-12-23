// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

// Writes the rendered page into dist/index.html, so the copy is readable before JavaScript runs.

import { renderToString } from "react-dom/server";
import { App } from "../src/App";

const path = new URL("../dist/index.html", import.meta.url);
const template = await Bun.file(path).text();
const host = process.env.VERCEL_PROJECT_PRODUCTION_URL;
const siteTags = host
  ? `<link rel="canonical" href="https://${host}/" />
    <meta property="og:url" content="https://${host}/" />
    <meta property="og:image" content="https://${host}/og.png" />`
  : "";

for (const marker of ["<!--app-->", "<!--site-url-->"]) {
  if (!template.includes(marker)) throw new Error(`dist/index.html has no ${marker} marker`);
}

const html = template
  .replace("<!--app-->", () => renderToString(<App />))
  .replace("<!--site-url-->", () => siteTags);
await Bun.write(path, html);
console.log(`Prerendered dist/index.html (${(html.length / 1024).toFixed(1)} kB)`);
