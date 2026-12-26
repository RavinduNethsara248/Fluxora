# Contributing to Fluxora

Thank you for your interest in contributing to Fluxora, a native macOS download manager built with SwiftUI!

Small, focused contributions are very welcome — see issues labelled `good first issue` or `help wanted` for a place to start. If you plan something larger, please open an issue first so we can agree on the approach before you invest time.

## Hard rules (please read before writing code)

These are deliberate project constraints, not preferences. Pull requests that break them will be asked to change, however good the code is:

1. **Native SwiftUI only.** No Electron, no web views as a substitute for native UI, no cross-platform UI frameworks.
2. **Command Line Tools only — no Xcode required.** The project must build with Swift Package Manager using only Apple's Command Line Tools. Do not add anything that requires Xcode, an `.xcodeproj`, or Xcode-only tooling.
3. **No SwiftUI macros.** `@State`, `@Observable`, and other SwiftUI macros do not compile under Command Line Tools (their macro plugin ships with Xcode), so they must not be used. View state lives in the observable model (`AppModel`, `@Published`, `@StateObject`) instead — see the note in `Fluxora/Sources/FluxoraApp/AppModel.swift`.
4. **Zero external dependencies.** Do not add Swift package dependencies to `Package.swift`. Use Foundation / system frameworks only. (Optional external command-line tools such as yt-dlp/ffmpeg/aria2c are a separate, already-documented runtime matter — do not add new ones without maintainer agreement.)
5. **Torrent seeding stays OFF** unless the maintainer explicitly asks otherwise. Do not add seeding, and do not change defaults or settings so that seeding turns on.

## Getting started

1. Fork the repository.
2. Clone your fork. Note the Swift package is nested: `Package.swift` lives in the `Fluxora/` subfolder of the repo, so after cloning you `cd` one level further in:

```bash
git clone https://github.com/<your-username>/Fluxora.git
cd Fluxora/Fluxora
```

3. Build and test:

```bash
swift build
swift test
```

4. Optionally run the app or the core-logic self-check:

```bash
swift run FluxoraApp
swift run FluxoraCLI self-check
```

Requirements: macOS 14 Sonoma or later and a Swift 6.0 toolchain (Command Line Tools are enough; Xcode is not required).

## Making a change

1. Create a branch from `main`, e.g. `git checkout -b fix/short-description`.
2. Keep the change focused: one issue or one logical change per pull request. Avoid drive-by reformatting of files you did not need to touch.
3. Add or update tests for behaviour you change. Tests live under `Fluxora/Tests/` (one test target per module, e.g. `FluxoraCoreTests`, `FluxoraOrganizeTests`).
4. Before opening the PR, make sure both pass from `Fluxora/Fluxora`:

```bash
swift build
swift test
```

5. Open the pull request against `main`, describe what changed and why, and link the issue it addresses (e.g. `Fixes #12`). Fill in the pull request template.
6. CI (GitHub Actions, `macos-latest`) must be green before merge. If CI fails on something unrelated to your change, say so in the PR rather than working around it silently.
7. `main` is protected: changes land via pull request, not direct pushes. The maintainer reviews and merges.

## How to contribute

- **Bug reports:** Use the Bug Report issue template and include your macOS version, Fluxora version, and steps to reproduce.
- **Feature requests:** Use the Feature Request issue template and describe the problem and proposed solution. Please check the hard rules above first — requests that need Xcode, SwiftUI macros, new dependencies, or torrent seeding will not be accepted.
- **Docs, tests, and accessibility** improvements are especially welcome as first contributions.

## Code style

- Follow standard Swift and SwiftUI conventions; prefer native macOS patterns and APIs.
- Keep views small and composable, and keep logic in the module it belongs to (`FluxoraCore`, `FluxoraEngine`, `FluxoraStore`, `FluxoraOrganize`, …) rather than in the app target, so it stays testable.
- Remember rule 3: no `@State` / `@Observable` or other SwiftUI macros.
- Add comments where the intent is not obvious.

## Commit messages

Use clear, conventional-style messages, for example:

- `feat: add pause and resume support`
- `fix: correct progress calculation`
- `docs: update installation instructions`
- `test: cover empty-filename fallback`

## License

By contributing, you agree that your contributions will be licensed under the [MIT License](LICENSE).
