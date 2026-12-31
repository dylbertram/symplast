# README screenshots

These are captures of the actual SwiftUI interface with isolated example data.
No live Mutagen sessions are created or changed.

From the repository root, regenerate the source images:

```sh
touch /tmp/example-ssh-agent.sock
HOME="$(mktemp -d)" SSH_AUTH_SOCK=/tmp/example-ssh-agent.sock \
    bash scripts/preview-ui.sh .report/readme --public --native
rm /tmp/example-ssh-agent.sock
```

The Settings view shows the SSH agent path it finds. The empty home and
placeholder socket keep your username and real agent path out of the images.
Look at both Settings images before committing them.

The native popover capture requires macOS screen-recording permission and briefly
shows a preview window. The README uses offscreen captures, so `--native` is only
needed if you want the AppKit popover arrow. Replace the public assets using this
mapping:

| Generated image in `.report/readme/` | Public asset |
| --- | --- |
| `sessions-light.png` | `sessions-light.png` |
| `sessions-dark.png` | `sessions-dark.png` |
| `new-session-dark.png` | `new-session-dark.png` |
| `new-session-light.png` | `new-session-light.png` |
| `settings-dark.png` | `settings-dark.png` |
| `settings-light.png` | `settings-light.png` |

Screenshots capture the current brand mark, so regenerate them after changing
`logo.svg`. The README's Spotlight/Finder icon uses
[`Resources/AppIcon-1024.png`](../../Resources/AppIcon-1024.png) directly.
