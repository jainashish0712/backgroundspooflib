# InstagramKeepAlive

A high-performance, battery-efficient iOS tweak for Instagram that implements **Surgical Warm-Start & Memory Purge Neutralization** (Approach 2).

## What It Does
When Instagram is minimized (swiped up to home or app switcher):
1. **Image Cache Retention**: Prevents Instagram from flushing its in-memory image caches while minimized.
2. **Zero Warm-Start Feed Reloading**: Spoofs warm-start refresh intervals to 24h and returns `NO` from the hot-start refresh check, neutralizing Instagram's forced feed reload on return.
3. **Exact Scroll Position Retention**: Blocks Instagram's automated `scrollToTopAnimated:` on warm-start restoration while preserving manual user scroll-to-top actions (e.g. tapping the status bar).
4. **0% Battery Waste & 0 Heating**: Unlike virtual keep-alive loops that spin background CPU threads, this tweak allows the iOS kernel to suspend threads naturally when minimized.

---

## Technical Mechanism (Approach 2)

### 1. Memory Purge Neutralization
- **Image Caches**: Suppresses `clearMemoryCache:` on `IGUnifiedImageMemoryCache`, `_IGImageServiceMemoryCache`, `MOSImageMemoryCache` and `_MOSImageMemoryCache` while the app is backgrounded. Video players are left alone so they pause normally.

### 2. Warm-Start Interval Spoofing (after the first background only; cold start is untouched)
- `-[IGMainFeedViewController shouldRefreshFeedOnHotStart]` -> Returns `NO`.
- `warmStartRefreshInterval`, `warmStartRefreshIntervalOnPeak`, `minimumWarmStartBackgroundedInterval`, `minimumWarmStartBackgroundedIntervalOnPeak` -> Return `86400.0s` (24h); `warmStartRefreshTimerInSeconds` -> `86400`.

### 3. Auto-Scroll, Tab & Viewport Retention
- From entering background until `kWarmStartGraceWindow` (2.0s) after returning, `scrollToTopAnimated:` is suppressed.
- In the same window, `UITabBarController` switches to the first (Home) tab are blocked if you left on another tab (e.g. Reels). Switches to other tabs (deep links) pass through. This only works if Instagram's tab container is a `UITabBarController`; the diagnostics below tell you.
- Outside the restoration window, all normal user gestures and manual refreshes remain fully functional.

### On-screen diagnostics (`kShowDiagnostics`, on for now)
- Cold launch: `KeepAlive: cold start | N hooks installed` plus the root view controller classes.
- About 5s after returning: `resumed after Xs | tab A -> now B | blocked N tab reset(s) ...` plus the root classes.
  - Banner missing entirely: the tweak isn't injected.
  - `tab -1`: Instagram doesn't use `UITabBarController`, and the class names shown tell us what to hook instead.

### Hook safety
- Each hook keeps the exact original implementation it replaced, so hooked subclasses and `[super ...]` calls chain correctly.
- A hook is installed only if the method's runtime type encoding matches it. A mismatch is skipped and logged (`Skipped -[Class sel]: encoding ...`) instead of reading the wrong registers.

---

## Build Instructions

### Using Theos:
```bash
make package
```

### Using standalone `build.sh`:
```bash
./build.sh
```

---

## Testing & Verification

Run the test suite:
```bash
python verify_syntax.py
python test_keepalive.py
```
