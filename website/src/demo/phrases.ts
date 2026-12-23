// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

export const LANGUAGES = [
  {
    code: "en",
    name: "English",
    greeting: "Hi Meera,",
    phrases: [
      "Move the review to Thursday at 4\u00a0pm.",
      "Ship the build, then tell the team.",
      "Lunch at one? I will bring the notes.",
    ],
  },
  {
    code: "hi",
    name: "हिन्दी",
    greeting: "नमस्ते मीरा,",
    phrases: ["कल सुबह 10 बजे मिलते हैं।", "मुझे मीटिंग के नोट्स भेज दो।", "आज का काम पूरा हो गया।"],
  },
  {
    code: "mr",
    name: "मराठी",
    greeting: "नमस्कार मीरा,",
    phrases: ["उद्याची मीटिंग दुपारी 3 वाजता आहे.", "मला पत्ता पाठवून दे.", "आजचं काम पूर्ण झालं."],
  },
] as const;

export type LanguageCode = (typeof LANGUAGES)[number]["code"];

export function language(code: LanguageCode) {
  return LANGUAGES.find((entry) => entry.code === code) ?? LANGUAGES[0];
}
