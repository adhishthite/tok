# Tok website

The product page for Tok. Vite, React, TypeScript and Tailwind CSS, prerendered to static HTML.

```sh
make install  # Install dependencies with Bun
make dev      # http://localhost:5179
make check    # Biome, TypeScript, unit tests and a production build
make preview  # Build, then serve dist/ at http://localhost:5180
```

## Deploy

Import the repository in Vercel and set **Root Directory** to `website`. `vercel.json` supplies
the build command, caching and security headers. The build reads
`VERCEL_PROJECT_PRODUCTION_URL` to write the canonical link and the social image URL.

## Where things are

| Path                     | Purpose                                                                         |
| ------------------------ | ------------------------------------------------------------------------------- |
| `src/sections/`          | One file for each part of the page                                              |
| `src/journey/`           | The scroll story. `timeline.ts` maps scroll to state, `stage.ts` moves the view |
| `src/light/`             | The capsules of light and the glass they pass through, in WebGL                 |
| `src/hud/`               | The overlay: spring, geometry, palette and shader, ported from `Sources/HUD`    |
| `src/demo/`              | The scripted dictation and the vocabulary example. No microphone, no network    |
| `src/parts/`             | The key, the text window and the controls                                       |
| `src/styles/`            | OKLCH tokens in `tokens.css`, then one file for each area                       |
| `scripts/prerender.tsx`  | Writes the rendered page into `dist/index.html`                                 |
| `scripts/subset-font.sh` | Rebuilds the Devanagari font. Run it after changing Hindi or Marathi copy       |

When `Sources/HUD` changes, update `src/hud/` to match. `src/tok.test.ts` holds the reference values.
After `make icon` at the repository root, run `make icons` here.

## Design rules

- Dark means nothing has been said yet. Blue is voice in flight. White is text that has arrived, or
  a control that takes you somewhere.
- Colors are `oklch()` and `color-mix(in oklch, ...)` only. Keep a hue on neutrals, so gradients do
  not pass through other colors.
- A glow must reach zero before the edge of the box that holds it.
- Everything on the journey stage is a function of scroll position, so it plays the same both ways.
- Write for people who use a Mac, not for people who build Tok.

The typeface is Anek by Ek Type, under the SIL Open Font License (`src/fonts/OFL-LICENSE.txt`).
