// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Security

// Only the disposable CI runner imports an identity. The P12 password is read
// from the environment and passed directly to Security, never a command argument.
guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
  ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted",
  CommandLine.arguments.count == 2,
  let encoded = ProcessInfo.processInfo.environment["DEVELOPER_ID_CERTIFICATE_BASE64"],
  let password = ProcessInfo.processInfo.environment["DEVELOPER_ID_CERTIFICATE_PASSWORD"],
  let data = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters)
else {
  fputs("Signing identity input is unavailable.\n", stderr)
  exit(1)
}
var keychain: SecKeychain?
let opened = SecKeychainOpen(CommandLine.arguments[1], &keychain)
guard opened == errSecSuccess, let keychain else {
  fputs("Could not open the temporary signing keychain.\n", stderr)
  exit(1)
}
var trusted: [SecTrustedApplication] = []
for path in ["/usr/bin/codesign", "/usr/bin/security"] {
  var app: SecTrustedApplication?
  guard SecTrustedApplicationCreateFromPath(path, &app) == errSecSuccess, let app else {
    fputs("Could not build signing access trust list.\n", stderr)
    exit(1)
  }
  trusted.append(app)
}
var access: SecAccess?
guard
  SecAccessCreate("Tok CI Signing" as CFString, trusted as CFArray, &access) == errSecSuccess,
  let access
else {
  fputs("Could not create signing access policy.\n", stderr)
  exit(1)
}
var items: CFArray?
let status = SecPKCS12Import(
  data as CFData,
  [
    kSecImportExportPassphrase as String: password,
    kSecImportExportKeychain as String: keychain,
    kSecImportExportAccess as String: access,
  ] as CFDictionary,
  &items)
guard status == errSecSuccess else {
  fputs("Could not import the signing identity.\n", stderr)
  exit(1)
}
print("Imported signing identity into the temporary CI keychain.")
