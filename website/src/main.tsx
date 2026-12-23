// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import "@fontsource-variable/anek-latin/standard.css";
import "./styles/index.css";
import { StrictMode } from "react";
import { createRoot, hydrateRoot } from "react-dom/client";
import { App } from "./App";

const root = document.getElementById("root");
if (!root) throw new Error("Missing #root");

const app = (
  <StrictMode>
    <App />
  </StrictMode>
);

// The production build is prerendered. The dev server is not.
if (root.firstElementChild) hydrateRoot(root, app);
else createRoot(root).render(app);
