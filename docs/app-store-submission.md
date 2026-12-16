# App Store submission

Researched August 2026 against Apple's own guidelines and documentation; updated 16 December
2026 after a full audit (accounts removed, app installing taken out of the store build, demo
computer added). Before every submission run the two repo checks and the scanner:
`sh scripts/check-store-build.sh`, `sh scripts/check-demo-machine.sh` and
`bash ~/.claude/hooks/app-store-compliance-guard.sh .` (or `/app-store-audit`). Every quoted rule
links to its source. Work top to bottom; the first section is the part that can actually
get the app rejected.

## The guideline that can kill this app is 4.2.7, not 2.5.2

Everyone assumes a terminal app dies on **2.5.2** ("may not download, install, or execute
code"). It almost certainly does not. That rule targets code executed *by the iOS app*. This
app sends keystrokes to a daemon on the user's own machine and receives rendered output; the
iOS binary executes nothing new. Termius, Blink, Prompt and Jump Desktop all ship on this
basis. The iSH rejection was about a *local* interpreter running on the device, and Apple
reversed it on appeal.

**The real landmine is [4.2.7 Remote Desktop Clients](https://developer.apple.com/app-store/review/guidelines/).**
Read the conditional at the top carefully:

> "If your remote desktop app acts as a mirror of **specific software or services** rather
> than a **generic mirror of the host device**, it must comply with the following: (a) The
> app must only connect to a user-owned host device that is a personal computer … and both
> the host device and client must be connected on a local and LAN-based network. … (e) Thin
> clients for cloud-based apps are not appropriate for the App Store."

Our screen feature is a generic mirror of the user's own Mac, so 4.2.7 should not bind. **But
the agent-activity view and the "answer the agent" surface can look to a reviewer like a
mirror of specific software** (Claude Code). If a reviewer applies 4.2.7, clause (a) bans
every non-LAN connection and (e) is fatal.

Mitigation, and it is mostly positioning:

1. Lead with **"a generic mirror of your own Mac"** in the description, the screenshots and
   the review notes. Say it in those words.
2. Never let the app look like it hosts, bundles or sells the agent. The agent is the user's,
   installed by them, running on their machine.
3. Satisfy (b) — all execution is host-side — and (c) — pairing is *initiated on the host*
   via the curl command. Say that explicitly; it is true and it helps.
4. Keep the UI from resembling an App Store view, per (d).

If rejected under 2.5.2 or 4.2.7, the right move is **one carefully argued appeal quoting the
"generic mirror" conditional**, not a resubmission with features stripped out.

**Do not** bundle a local interpreter, a package manager, or any scripting engine that can
fetch and run remote code. Each of those converts us into the iSH fact pattern.

## The reviewer cannot install our daemon — 2.1(a)

This is the second real risk, and Apple provides the escape hatch in the rule itself:

> "If you are unable to provide a demo account due to legal or security obligations, you may
> include a **built-in demo mode** in lieu of a demo account **with prior approval by
> Apple**. Ensure the demo mode exhibits your app's full features and functionality."

And from [App Review](https://developer.apple.com/distribute/app-review/): for features that
"require an environment that is hard to replicate or require specific hardware, be prepared
to provide a demo video or the hardware."

Do all three, belt and braces:

- [x] **The demo computer** (`Shared/DemoMachine.swift`): "Try the demo computer" on the
      empty Machines tab or the pair sheet. No pairing, no network. An answerable question, a
      second one that arrives after half a minute, sample terminals, files, and a screen that
      follows the trackpad and typing. The watch shows the same demo through the phone.
- [ ] **A live throwaway host** kept up for the whole review window, with its pairing code
      in the review notes so a reviewer can drive the real product.
- [ ] **An unlisted demo video**, 2–3 minutes, showing the curl install on a real Mac through
      to answering an agent on the wrist.

Request the "prior approval" for demo mode in the App Review notes on the **first**
submission, so it is on the record.

## Everything must be described in the review notes — 2.3.1(a)

> "Don't include any hidden, dormant, or undocumented features … All new features,
> functionality, and product changes must be described with specificity in the Notes for
> Review section of App Store Connect (generic descriptions will be rejected)."

Hiding screen control behind a flag to sneak past review is itself a violation, and a
developer-account-level risk under 2.3.1(b).

### Review notes (paste into App Store Connect, fill the two blanks)

```text
1. WHAT IT IS
A client for the user's own Mac and Linux computers. It is a generic mirror of the host
device; it does not mirror or resell any specific third-party software or service.

2. HOW TO TEST WITHOUT A COMPUTER
Open the app > Machines > "Try the demo computer". No pairing, sign-in or network needed.
- "Needs you" shows a sample agent waiting for permission: tap Continue, or Open session
  and pick an answer.
- After about 30 seconds a second sample agent asks a question; if notifications are
  allowed a banner appears.
- Terminal tab: open a session, read it, type into it, start a new one, browse files.
- Machines > demo-mac > screen: move the pointer, click and type; the picture follows.
- Apple Watch: open the app with the iPhone app open; it shows the same demo.
We request approval for this built-in demo mode under guideline 2.1(a). The app needs
software running on the user's own computer, which we cannot supply as an account.

3. HOW TO TEST WITH A REAL COMPUTER
Demo video: <URL>
Live test machine and pairing code: <address, code, valid until>

4. ACCOUNTS AND PURCHASES
There are no accounts and nothing to buy.

5. GUIDELINE 2.5.2 / 4.7
The app contains no interpreter, downloads no code and cannot install apps. Everything runs
on the user's own computer; the app sends keystrokes and receives text and pictures, as any
SSH or VNC client does. Web apps in the Apps tab open in Safari from the user's computer.

6. GUIDELINE 4.2.7
The app mirrors the host device generally (terminal, files, whole screen), not specific
software. Pairing starts on the user's own computer.

7. DATA
The app sends us nothing on its own. Settings > Report a problem sends a report only when
the user taps Send; the screen lists what is sent. Privacy policy: Settings > Privacy policy.

8. EXTERNAL SERVICES
Apple Push Notification service (alerts sent by the user's own computer), Apple speech
recognition (dictation; on the device when the language supports it) and Supabase (stores
problem reports).
```

## Privacy — what the label must say

**Not "Data Not Collected".** That was right until Report a problem started sending reports to
our database (0.8). Apple lets a feedback form go undeclared only when it meets every point
of its [optional disclosure](https://developer.apple.com/app-store/app-privacy-details/) list,
including showing the user's name in the form, and ours does not. So the App Store Connect
answers must match `iOS/PrivacyInfo.xcprivacy`:

| Data type | Why | Linked to the user | Tracking |
|---|---|---|---|
| Contact Info: Email Address | optional contact e-mail in a report | yes | no |
| User Content: Customer Support | the report itself | yes | no |
| User Content: Photos or Videos | a screenshot or recording the user picks | yes | no |
| Diagnostics: Other Diagnostic Data | the redacted diagnostic bundle | yes | no |

Purpose for all four: App Functionality. Nothing else is collected by the apps. The daemon is
separate software with its own disclosed heartbeat (`MESHD_TELEMETRY=off` stops it); never
write "no telemetry". Adding analytics, crash reporting or a relay to the apps changes this
table: change the label, the manifest and `web/privacy.html` before shipping it.

- [ ] **Deploy `web/privacy.html` before submitting.** The live page was still the 25 August
      text on 16 December: it says "Data Not Collected" and leaves out problem reports, and the
      app links to it. Check: `curl -s https://mesh.lesearch.ai/privacy | grep -c Dictation`.
- [x] **Privacy policy in two places** (in the app: Settings › Privacy policy; App Store
      Connect still needs the URL https://mesh.lesearch.ai/privacy) — 5.1.1(i) requires it in App Store Connect metadata
      *and* "within the app in an easily accessible manner".
- [x] **`PrivacyInfo.xcprivacy` on the iOS, watch and widget targets**:
      `NSPrivacyTracking=false`, empty `NSPrivacyTrackingDomains`, the four collected types
      above on iOS and none elsewhere, and `NSPrivacyAccessedAPITypes` for what we use —
      almost certainly UserDefaults **CA92.1**, plus FileTimestamp **C617.1** if we cache
      scrollback or frames, DiskSpace **E174.1** if we check free space, and SystemBootTime
      **35F9.1** if elapsed-time clocks are used (they are, for the connection grace window).
      With no third-party SDKs we skip the SDK signature list entirely.
      ([reference](https://developer.apple.com/documentation/BundleResources/describing-use-of-required-reason-api))
- [ ] **`ITSAppUsesNonExemptEncryption` = false** in Info.plist. HTTPS/TLS via URLSession,
      Keychain and CryptoKit are exempt. This also stops App Store Connect asking the export
      questionnaire on every build.
      **Re-evaluate if we ever roll our own crypto** — a custom pairing handshake or our own
      framing over a raw socket could push us out of the exemption.
- [x] **No accounts** (removed 16 December 2026; `check-store-build.sh` keeps it so).
      5.1.1(v): apps with account creation must offer in-app account
      deletion. Having no accounts avoids that entirely, and trivially satisfies 4.2.7(c) if
      it is ever applied.

## Assets

watchOS ships **inside the iOS app record** — one listing, one review. No standalone watch
app is needed, which is right since the phone does pairing. **Apple Watch does not support
App Previews at all**, so the watch story has to be told inside the iPhone preview.

**iPhone screenshots** — 6.9" is required. Accepted portrait sizes: `1260x2736`, `1290x2796`,
or `1320x2868`. Upload only the 6.9" set; smaller sizes are scaled automatically. 1–10 per
app, no alpha channel.

**Apple Watch screenshots** — required, and **one size used consistently across every
localization**. Series 10 / 11 = `416x496` is the sensible default. (Ultra 3 = 422x514,
Ultra 2 = 410x502, Series 9/8/7 = 396x484, SE = 368x448.)

**App preview video** — 15–30s, ≤500MB, up to 3. H.264 High ≤L4.0, ≤30fps, 10–12 Mbps VBR.
iPhone accepts `886x1920` portrait. Stereo AAC 256kbps.

2.3.3: "Screenshots should show the app in use, and not merely the title art, login page, or
splash screen." **Do not lead with the pairing screen.** Lead with an agent waiting on the
wrist, a live terminal, and the Mac mirrored. Overlays and captions are explicitly allowed.
2.3.10: no other-platform devices or logos in the imagery. 2.3.8: metadata must hold to a 4+
rating — no profanity in captured terminal output.

### Producing them

```bash
xcrun simctl list devices available
xcrun simctl boot "iPhone 16 Pro Max"            # 1320x2868 -> the 6.9" slot
xcrun simctl boot "Apple Watch Series 10 (46mm)" # 416x496
```

```bash
xcrun simctl status_bar "iPhone 16 Pro Max" override --time "9:41" --dataNetwork wifi --wifiMode active --wifiBars 3 --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100
```

```bash
xcrun simctl io "iPhone 16 Pro Max" screenshot --type png ~/shots/ios-01.png
```

```bash
xcrun simctl io "Apple Watch Series 10 (46mm)" screenshot ~/shots/watch-01.png
```

A hidden alpha channel is the most common `IMAGE_TOOL_FAILURE`. Strip it and verify the exact
pixel size — `1320x2867` is rejected from a `1320x2868` slot:

```bash
sips -s format png --setProperty hasAlpha false in.png --out out.png && sips -g pixelWidth -g pixelHeight out.png
```

Recording, then transcoding to spec with a silent stereo track (App Store Connect rejects a
video with no audio track):

```bash
xcrun simctl io booted recordVideo --codec h264 --mask black ~/shots/raw.mov
```

```bash
ffmpeg -i raw.mov -f lavfi -i anullsrc=channel_layout=stereo:sample_rate=44100 -vf "scale=886:1920:force_original_aspect_ratio=decrease,pad=886:1920:(ow-iw)/2:(oh-ih)/2,fps=30" -c:v libx264 -profile:v high -level 4.0 -b:v 11M -maxrate 12M -bufsize 24M -pix_fmt yuv420p -c:a aac -b:a 256k -ar 44100 -ac 2 -shortest -t 28 preview-69.mp4
```

**Dates to plan for:** builds made with the iOS 27 SDK and iPhone Duo screenshots are required
from 1 April 2027. Answer the updated age-rating questionnaire before the next submission.

Upload screenshots **serially** — uploading many at once is a known cause of
`IMAGE_TOOL_FAILURE`. Scrub any TestFlight chrome, debug banners or staging hostnames from
captures; one documented rejection was for a screenshot still showing a "Back to TestFlight"
button.

## App identity is accepted debt — never "fix" it in a branding sweep

The bundle ids (`com.lecoder.meshwatch`, `com.lecoder.meshwatch.*`, `com.lecoder.meshdesktop`),
the APNs topic (`com.lecoder.meshwatch`), and the `meshwatch://` pairing URL scheme are
internal names pinned by the live App Store Connect app record (6803438426, on TestFlight).
Changing the bundle id means a **new** App Store app: a new TestFlight link, every tester
re-invited, every machine re-paired, and push broken until the APNs topic moves with it.
These identifiers are invisible to customers — the display name everywhere is LeSearch Mesh.
The decision is: keep them forever, and keep them out of scope for any rename or branding
pass. User-facing *strings* say LeSearch Mesh; identifiers stay `com.lecoder.*`.

## Two things outside the store that will bite

- [ ] **Local network permission.** Since iOS 14, LAN discovery needs
      `NSLocalNetworkUsageDescription` and an `NSBonjourServices` array. The system prompt is
      a cliff for a non-technical user: deny it once and discovery silently returns nothing
      forever, with recovery buried in Settings › Privacy & Security › Local Network. Build a
      pre-prompt explainer, and a diagnostic that detects the denial and deep-links via
      `UIApplication.openSettingsURLString`.
- [ ] **`meshd` must be Developer ID signed and notarized.** It is true that curl-downloaded
      files skip the quarantine attribute and therefore Gatekeeper — but relying on that is
      fragile and unacceptable for this audience. It is also load-bearing for the
      Accessibility and Screen Recording grants, which are **per-binary**: re-signing changes
      the identity and re-triggers the prompts.

## TestFlight — the vehicle for the first users

Internal testers: up to 100 team members, **no Beta App Review**, builds distribute
immediately. That is the right path for the first cohort.

External testers: up to 10,000, and Apple requires the first build to be approved by App
Review for TestFlight. Expect roughly 24 hours for that first external build; later builds of
the same version usually reach existing testers within minutes unless entitlements, privacy
strings or marketing copy changed. Builds expire after 90 days. A public TestFlight link
allows recruiting from a launch post without collecting emails.

Review timing generally: "On average, 90% of submissions are reviewed in less than 24 hours."
Appeals go to the App Review Board — one appeal per rejection, with specific reasons.
