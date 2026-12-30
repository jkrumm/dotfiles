# Vendored texts

Copied unchanged from upstream, each folder with its `LICENSE` (MIT, © Paul Hudson). Our guidance goes in `rules/swift.md` or `SKILL.md`, never into a copy.

| Folder | Upstream, directory | Pinned commit | Commit date |
|-|-|-|-|
| `references/swiftui/` | `twostraws/SwiftUI-Agent-Skill`, `swiftui-pro/` | `f2920b63995263f57b3e198674e89a602efba6d2` | 2026-10-26 |
| `references/concurrency/` | `twostraws/Swift-Concurrency-Agent-Skill`, `swift-concurrency-pro/` | `bee3f69ba17142da148d3c5406f148ed62592b69` | 2026-05-17 |
| `references/testing/` | `twostraws/Swift-Testing-Agent-Skill`, `swift-testing-pro/` | `2d6bba14a3c8bf3694f218b92fffe617c41ae43e` | 2026-05-17 |

Taken from each directory: `SKILL.md` (renamed to `INDEX.md`, so that it is not a skill of its own) and `references/`. Left out: icons, `agents/`, plugin files and nested copies. The licence is the upstream repository's root `LICENSE`.

## Update

```bash
d=$(mktemp -d)
git clone https://github.com/twostraws/<upstream> "$d/u"
git -C "$d/u" diff <pin>..HEAD -- <directory>/     # read it first: these texts steer the agent
dst=skills/swift/references/<folder>
rm -rf "$dst/references"
cp -R "$d/u/<directory>/references" "$dst/"
cp "$d/u/<directory>/SKILL.md" "$dst/INDEX.md"
cp "$d/u/LICENSE" "$dst/LICENSE"                   # confirm it is still MIT
```

Then set the pin and date above. Reject or answer in `rules/swift.md` any new instruction that contradicts it.
