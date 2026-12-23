// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import type { ReactNode, Ref } from "react";
import type { LanguageCode } from "../demo/phrases";

interface WindowProps {
  title: string;
  children: ReactNode;
  footer?: ReactNode;
}

/** A light macOS text window. White on this page always means text that has arrived. */
export function TextWindow({ title, children, footer }: WindowProps) {
  return (
    <div className="window">
      <div className="window-bar">
        <span className="window-lights" aria-hidden="true">
          <i />
          <i />
          <i />
        </span>
        <span>{title}</span>
      </div>
      <div className="window-text">{children}</div>
      {footer && <div className="window-foot">{footer}</div>}
    </div>
  );
}

/** Text with its arrival highlight. The highlight covers the trailing space Tok adds. */
export function Landed({ text, language }: { text: string; language: LanguageCode }) {
  return (
    <span lang={language} className="landed">
      {text}{" "}
    </span>
  );
}

export function Caret({ ref }: { ref?: Ref<HTMLElement> }) {
  return <i ref={ref} className="caret" aria-hidden="true" />;
}

/** What is on the clipboard right now. It turns over when the contents change. */
export function Clipboard({ content, note }: { content: string; note: string }) {
  return (
    <span className="clipboard">
      <svg viewBox="0 0 16 18" fill="none" aria-hidden="true">
        <rect x="1.75" y="3" width="12.5" height="13.25" rx="2.4" />
        <path d="M5.25 4.75V3a1.25 1.25 0 0 1 1.25-1.25h3A1.25 1.25 0 0 1 10.75 3v1.75Z" />
      </svg>
      <span className="clipboard-words">
        <span className="clipboard-note">{note}</span>
        <span key={content} className="clipboard-content">
          {content}
        </span>
      </span>
    </span>
  );
}
