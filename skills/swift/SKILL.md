---
name: swift
description: Swift and SwiftUI reference texts - SwiftUI views, data flow, navigation, layout and accessibility; actors, async/await, Sendable and isolation errors; Swift Testing. Use before writing or reviewing Swift code of one of these kinds, or when a concurrency diagnostic or a flaky test needs a cause.
---

# Swift

The repo's system floor and rules win over these texts, which assume iOS 27: check the deployment target before you apply advice for a version, and leave the target as it is. What holds in every Swift repo is in `rules/swift.md`.

Read the `INDEX.md` of the folder that fits, then only the files it names for the work at hand. Each path an index names is relative to its own folder.

| Code | Read first |
|-|-|
| SwiftUI views, data flow, navigation, layout, design, accessibility | `references/swiftui/INDEX.md` |
| Actors, `async`/`await`, `Sendable`, cancellation, isolation errors | `references/concurrency/INDEX.md` |
| Writing or reviewing tests, async tests, a move from XCTest | `references/testing/INDEX.md` |

The folders are vendored and unchanged. Source and update steps: `VENDORED.md`.
