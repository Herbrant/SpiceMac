# AGENTS.md

This file provides guidance to AI coding agents when working with code in this repository.

MetalSpice is a native SPICE client for macOS: the protocol is written in Swift, the display is
drawn with Metal, the interface is SwiftUI. Minimum system: macOS 26.

## Git

Run `git config core.hooksPath .githooks` once per clone.

- **Conventional Commits**, in English: `type(scope): description`, subject of 72 characters at most.
  - Types: `feat`, `fix`, `perf`, `refactor`, `test`, `docs`, `build`, `ci`, `chore`.
  - Scopes (optional): `protocol`, `transport`, `client`, `renderer`, `app`, `usb`, `testserver`.
  - Breaking change: `!` before the colon and a `BREAKING CHANGE:` footer.
- **Never add coding-agent attribution** to commits or pull requests: no `Co-Authored-By` for an
  agent, no "Generated with". The only author is the one in the git configuration.
- Small, coherent commits; each one builds and passes the tests.
- Do not push, tag or create remotes unless asked.

`.githooks/commit-msg` enforces the format and the attribution rule. Do not bypass it with
`--no-verify`.
