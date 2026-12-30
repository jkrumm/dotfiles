---
description: Swift in any of our repos — new SDKs, the older CI compiler, lint, errors, focus and animation, concurrency, tests and builds.
paths: ["**/*.swift", "**/Package.swift", "**/project.yml", "**/*.xcconfig"]
---

# Swift

A repo's own Swift rules win. This is what holds in every repo. Deeper texts on SwiftUI, concurrency and Swift Testing: skill `swift`.

## Writing it

- **Your memory ends before iOS 27 and macOS 27.** Read the SDK or `/research`, compile, then name an API.
- **CI may compile with an older Xcode (26.6).** That compiler crashes on `catch let error where` under typed throws, and gives up on deeply nested closures: write the closure's type.
- **A red lint is an instruction.** Change the code. To excuse it, excuse one line and give the reason.
- **`try?` only where the loss does not matter.** Unreadable is not empty: set the file aside, so the next write does not destroy it.
- **Focus returns** to where it was when a search, sheet or palette closes.
- **One identity through an animation,** so it can turn round halfway. With basalt-swift, animate through `basaltAnimation`.

## Concurrency and structure

- **An app target may default to `MainActor`, a package does not.** Mark work that must leave the actor `@concurrent`.
- **Behaviour lives in a package with a test,** wiring in the app.
- **Tests wait on a signal,** never on a sleep or a yield loop, which pass or fail with the load of the machine.

## Building it

- **Build through `make`:** a bare `swift build` can peak above 3 GiB, and leads build at once on one machine.
