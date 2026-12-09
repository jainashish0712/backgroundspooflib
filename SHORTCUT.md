# One-tap update Shortcut (iPhone)

Each successful push to `dev` publishes a GitHub release marked **Latest**. This repo is public, so no login is needed. This link always points to the newest build:

```
https://github.com/jainashish0712/backgroundspooflib/releases/latest/download/InstagramKeepAlive.dylib
```

Use `/releases/latest/download/`, **not** `/releases/download/latest/`. The second form downloads an old release from Oct 28 that is attached to a tag named `latest`.

## Shortcut actions
1. **URL**: the link above.
2. **Get Contents of URL**: leave the method as GET.
3. **Save File**
   - Turn **Ask Where to Save** off.
   - Set the destination to the LiveContainer tweak folder in the Files app where `InstagramKeepAlive.dylib` lives now.
   - Turn **Overwrite If File Exists** on. If it's off, the new build is saved as `InstagramKeepAlive 2.dylib`, and LiveContainer would likely load both copies, so every hook would run twice.

After it runs, force-close Instagram in LiveContainer and reopen it. Tweaks are loaded only when the app launches.

## Notes
- Only pushes to `dev` publish a release. Other branches and pull requests only build. If a build fails, nothing new is published, and the Shortcut downloads the previous build again.
- The tap is manual. Shortcuts can't trigger when a GitHub build finishes.
- After the app relaunches, the on-screen diagnostic shows how many hooks were installed. That confirms the new dylib loaded.
