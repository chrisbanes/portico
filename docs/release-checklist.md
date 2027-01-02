# Release checklist

Acceptance of one signed candidate build: signed service registration
([#134](https://github.com/chrisbanes/portico/issues/134)), Public Access on a
real tailnet ([#80](https://github.com/chrisbanes/portico/issues/80)) and Launch
at Login ([#87](https://github.com/chrisbanes/portico/issues/87)). Run the steps
in order. A failed step stops the release, and you do not go on to step 6.

> [!WARNING]
> **Do not open the candidate on your own Mac account before step 6**, not even
> from the mounted DMG. Its first launch asks a running Portico to quit,
> registers the background service and converts your saved data, without asking
> you. v0.0.2 cannot use that data afterwards and there is no automatic
> downgrade.

[`Scripts/release-check.sh`](../Scripts/release-check.sh) runs most of steps 1,
3, 4 and 5 on your spare Mac and prints a `PASS` or `FAIL` line for each result.
In the app you click only **Turn Off** and **Turn On** for the background
service, and **Enable** and **Disable Launch at Login**. Outside it you may have
to allow Portico in Login Items, and you approve two Tailscale sign-ins in a
browser.

The expected results come from the code and its tests. Neither this checklist
nor the script has been run against an ordinary Mac yet, only on GitHub's
runners. Anything marked **Unverified** is something the code cannot settle:
record what you see instead of treating a difference as a failure.

## What a GitHub runner can check first

The **Release check** workflow runs the parts of steps 1, 3 and 6 that need no
person, on GitHub's macOS 26 and macOS 27 runners, so that they need no space on
your Mac. Start it from `main` with an unpublished `0.x.y` version:

```shell
gh workflow run release-check.yml --ref main -f version=0.0.3
```

It builds, signs and notarizes a candidate and a previous build once, as in step
0, and checks that same candidate on both. It creates no tag or release. The
builds pass between its jobs only encrypted, and are deleted after a day.

| Part | On the runner | Still manual |
| --- | --- | --- |
| Step 1 | all three commands, with real clicks on **Turn Off** and **Turn On** | whether an ordinary Mac asks for approval in Login Items |
| Step 3, updating a running service | `update-without-portals`, then `portals` and `update`: the service is replaced, and the running Portal keeps its node ID, URL and sign-in and answers HTTPS | a person's sign-in in a browser |
| Step 3, updating while turned off | `update-turned-off`, **Turn On** and `turned-on`, with the same Portals. Then the stopped Portal is started, and kept its node ID, URL and sign-in across both updates | the same |
| Step 6, the upgrade | the published v0.0.2 is installed, a Portal is added by clicking, and the candidate replaces it: the results in item 8, and that the Portal stays up after Portico quits | your own install and data, Homebrew, Launch at Login, and everything after a logout |
| Steps 2, 4 and 5 | nothing | all of it |

On the runner, Portals join a throwaway tailnet with a key instead of a person's
sign-in. The key is taken from macOS and deleted **before** each update and
upgrade, so a Portal that comes back online kept its sign-in. A second tailnet
client on the same runner, with no network interface, compares the node ID and
asks for the page. The key is an exception for this test only: Portico itself
still does not accept auth keys
([ADR 0003](adr/0003-use-browser-authentication-and-manual-cleanup.md)).

The tailnet must be a throwaway one that holds nothing else, because the run's
credential can delete devices. It needs MagicDNS, HTTPS certificates and the tag
`tag:release-check`. Create an OAuth client with that tag and write access to
auth keys and devices.

Its secret is `TS_OAUTH_CLIENT_SECRET` in the `release-check` environment.
**Before** you save it, open **Settings** > **Environments** > **release-check**,
set **Deployment branches and tags** to **Selected branches and tags**, and allow
only `main`. Without that, anyone who can push a branch can change the workflow
there and read the secret. To try a workflow change from another branch, allow
that branch too, and remove it again afterwards.

Without the secret the run fails. Each job deletes its key and its devices at the
end. If that step fails or the job is killed, delete the devices named after the
run ID in the Tailscale admin console. The key expires after an hour.

A green run does **not** replace these steps on a spare Mac:

- **It is not your Mac, or an ordinary one.** The runners have System Integrity
  Protection turned off, and Accessibility and Full Disk Access already granted
  to the tools that run the script. They cannot show whether macOS asks for
  approval or stops Terminal from replacing Portico.
- **It cannot restart or log out.** So it does not show that the service and its
  Portals come back after a restart or a new login, before or after the upgrade,
  or that Launch at Login works.
- **Its upgrade is the simplest one.** The v0.0.2 data is minutes old and holds
  one enabled Portal for a Local App. It quits v0.0.2 with SIGTERM, not from the
  menu bar. Your data may hold more: do step 2 before step 6.
- **It is not your candidate.** The workflow throws its DMGs away. Steps 4 to 6
  use the one you build in step 0, from the same commit if you choose, but with
  another signature.
- **It does not check the menu bar item on macOS 27.** On macOS 27.0.1, an
  accessibility click did not open it on the signed build
  ([run 53135475797](https://github.com/chrisbanes/portico/actions/runs/53135475797)).
  This is macOS, not the runner, System Events or Portico. In
  [run 53218800855](https://github.com/chrisbanes/portico/actions/runs/53218800855),
  an accessibility press on the debug **Portico Dev** app's item reported success
  and opened nothing. A minimal SwiftUI `MenuBarExtra` with the window style, and
  a plain `NSStatusItem` with an `expandedInterfaceDelegate`, failed in the same
  way, while items with a menu or a button action opened. A synthetic mouse click
  opened Portico Dev's. The workflow then opens Settings from the app menu and
  says so. Open it from the menu bar item yourself.
- **It does not check VoiceOver on the menu bar item.** With VoiceOver on, on
  macOS 27.0.1, Control-F8 opened the window of Portico Dev, the first item
  there, and VoiceOver read it (runs
  [53226786482](https://github.com/chrisbanes/portico/actions/runs/53226786482)
  and
  [53231026891](https://github.com/chrisbanes/portico/actions/runs/53231026891)).
  Whether VoiceOver's own keys open it is not known: the automation never both
  moved VoiceOver to Portico Dev's item and activated it, and on macOS 27 a
  prompt to allow control of VoiceOver stayed unanswered. On macOS 27, press
  Command-F5 to turn on VoiceOver. Hold Control-Option and press M twice. Press
  Control-Option-Left or Right Arrow until you reach the item that VoiceOver calls
  "Portico". Press Control-Option-Space.
  **Record** the name VoiceOver read and whether the window opens. Press
  Command-F5 again to turn VoiceOver off.
- **Look for `NOT CHECKED` and `MANUAL` in the log.** The script and the workflow
  print them for what they left out.

A red run stops the release, unless the log shows that the runner was at fault.

## Before you start

You need:

- the Mac you build on, with the release credentials;
- a spare Mac, or two, with a disposable install of macOS 26 and one of
  macOS 27, with no Portico on either. A second user account on your own Mac is
  not enough, because it shares `/Applications`. Use an administrator account,
  work in Terminal while logged in at that Mac, and install the Xcode command
  line tools for `python3`;
- the spare Mac **not** on your tailnet. It stands for the public internet;
- your Mac with the real v0.0.2 install;
- admin access to your tailnet, with MagicDNS and HTTPS certificates on;
- a second device that **is** on the tailnet.

Record the script's output for each step. It is safe to share, except the
sign-in URLs that `portico login` prints. Never record tailnet names, Portal URLs
or Assigned Names, IP addresses, node IDs, sign-in URLs, keys, tokens, host names
or user names. `portico list`, `status`, `url` and `diagnostics` and screenshots
contain some of these, so redact them before sharing.

### What this checklist cannot cover

- **The published DMG is not the one you test.** The **Publish release**
  workflow builds again from `main`. There is no supported way to publish a DMG
  you have already qualified. See [After publishing](#after-publishing).
- **Only `0.x.y` versions.** The workflow and the Fastlane lanes refuse `1.0.0`.
  Public Access is planned for 1.0, so releasing it as 1.0 needs a change to
  both first.
- **The first-launch Gatekeeper prompt.** A DMG you copy yourself is normally
  not quarantined. The build and the script still run `spctl --assess`.
- **What is on screen or spoken.** Nothing here checks dialog wording, notes,
  the menu bar item or VoiceOver on the signed build. See below.

### Covered by automated tests, not by this checklist

These tests run in CI against unit fakes or the debug **Portico Dev** app with a
fake service, never the signed build.

| Not checked by hand | Tests | Not covered by any test |
| --- | --- | --- |
| Make Public warning, cancel and confirm | `PorticoUITests.testNativeDestructiveConfirmationAndRecoveryFocus` (cancels with Escape), `PortalPresentationTests.testPublicAccessWordingStatesTheFacts`, `PortalControllerTests.testMakePublicNeedsTheConfirmedWarningAndIsSentOnce`, `TestConfirmation` (CLI) | |
| Blocked guidance, Retry, Enabled note, state text | the same UI and wording tests, `PortalPresentationTests.testPublicAccessProjection` | the **How to set up Tailscale Funnel** link |
| **Blocked** readable without colour | `PortalPresentationTests.testSummariesNamePublicAccessOnlyWhileItMatters` | **Blocked** on the real sidebar icon or menu bar row |
| VoiceOver announcements | `PortalPresentationTests.testAnnouncementWording`, `PortalControllerTests.testPublicAccessOutcomeIsAnnouncedOncePerChange` | the app posting them to macOS; **nobody hears real VoiceOver on a signed build** |
| Diagnostics report | `TestPublicAccessDiagnostics` (service), `DiagnosticsTests.testPublicAccessModeAndStatusChangesRecordNewHistoryEntries`, `PortalControllerTests.testSelectionDraftIsolationAndDiagnosticsDispatch` and `testBrowserOpensOnceForTheMatchingRequestOnly` | clicking **Copy Report** |
| Background service status and approval | `BackgroundServiceTests.testApprovalLeadsToConnection`, `testTurnOffPersistsAndTurnOnRegistersAgain`, `testEnabledIsNotShownAsRunning` | the **Background Service** section and its Turn Off dialog on screen |
| Launch at Login statuses, and a login item removed in System Settings | `LaunchAtLoginTests.testApprovalAndUnavailableStatesExposeOnlyTheirFixedActions`, `testDisableFailureKeepsLiveStatusAndExternalRefreshDoesNotMutateOfferHistory`, `testApplicationActivationRefreshClearsRegistrationFailureAfterExternalStatusChange` | the **Startup** section on screen, its status words, or a real login item being removed |

## 0. Build the candidate without publishing

`fastlane mac build` builds, signs, notarizes, staples and verifies the DMG. It
uploads the DMG to Apple's notary service and publishes nothing. Do not use the
`mac release` lane or the workflow.

On a clean checkout of the commit you want to release, with Xcode 26.3, XcodeGen
and Ruby 3.3, and a Developer ID Application certificate in your keychain, run
the following. `git status` must print nothing, `find-identity` must list the
certificate, `go1.26.5` is the release workflow's Go version and `VERSION` is an
unpublished `0.x.y`:

```shell
git fetch origin && git switch --detach origin/main
git status --porcelain
git rev-parse HEAD
export GOTOOLCHAIN=go1.26.5
export DEVELOPER_DIR=/Applications/Xcode_26.3.app/Contents/Developer
security find-identity -v -p codesigning
bundle install

export APPLE_NOTARY_KEY_BASE64="$(base64 < /path/to/AuthKey_….p8)"
export APPLE_NOTARY_KEY_ID=…
export APPLE_NOTARY_ISSUER_ID=…

VERSION=0.0.3
bundle exec fastlane mac build version:$VERSION
bundle exec fastlane mac build version:$VERSION \
  output_directory:"$PWD/.build/release-previous"
shasum -a 256 .build/release/Portico-$VERSION-arm64.dmg \
  .build/release-previous/Portico-$VERSION-arm64.dmg
```

The first DMG is the **candidate**. The second is the **previous build**, used
only to test an update in step 3, because no published release contains the
background service. It comes from the same commit; its signature, and so its
service's hash, differs.

Copy three files into one folder on the spare Mac: the candidate DMG as
`candidate.dmg`, the previous one as `previous.dmg`, and
`Scripts/release-check.sh`. Do not open the DMGs; the script mounts them.

- **Expected:** each build ends with `Portico release artifact verification
  passed`.
- **Record:** commit, version, Xcode version, both DMG hashes.
- **If it fails:** there is no candidate. The notary log is printed by the lane.

## 1. Register, survive quit, unregister (macOS 26 and 27)

This is the first gate in #134. Do all of it on the macOS 26 install, then on
the macOS 27 install, from the folder with the three files.

`register` refuses a Mac that has any trace of Portico. It installs and opens
the candidate, sets operational-support logging to disabled, quits Portico and
checks that the service carries on, then opens Portico again. It quits Portico
with SIGTERM, which is not the same as choosing **Quit Portico** from the menu
bar.

```shell
bash release-check.sh register candidate.dmg
```

If Portico says **Approval required**, allow it in Login Items and **record**
that macOS asked. Then open Settings from the menu bar item, click **Turn Off…**
and **Turn Off**, and run this, which also reopens Portico and checks that the
service stays off:

```shell
bash release-check.sh turned-off
```

In Settings, click **Turn On**, then:

```shell
bash release-check.sh turned-on
```

**If it fails**, the build cannot be released. If the service did not start,
collect the system log, and redact it:

```shell
sudo /usr/bin/log show --last 10m --info --style compact --predicate \
  "process IN {'launchd', 'smd', 'backgroundtaskmanagementd', 'amfid', 'syspolicyd'} AND eventMessage CONTAINS 'dev.chrisbanes.Portico'"
```

If macOS stops Terminal from replacing Portico in step 3, allow it under
**Privacy & Security** > **App Management** and run the command again.
**Unverified:** whether macOS does this.

## 2. Milestone M, before any upgrade

> [!WARNING]
> Do this on your real Mac **before** step 6. Do not open the candidate here.

Follow [Milestone M](service-lifecycle.md#milestone-m-manual), steps 1 to 5, from
the candidate's commit with `export GOTOOLCHAIN=go1.26.5`. It runs a service
built from source against a **copy** of your data, while v0.0.2 is quit. It does
not upgrade the install, and it does not test the signed binary; step 6 does.

- **Expected:** `startupFailure=` is empty, the Portal is `enabled`, and the
  node ID hash and HTTPS status are unchanged in every check, including the last
  one with v0.0.2 reopened.
- **Record:** "unchanged" or "changed", and the HTTP status codes.
- **If it fails:** do not upgrade. A startup failure means the service cannot
  import your data. A changed hash means the Portal would lose its identity.

## 3. An app update replaces the service

Use one of the installs from step 1. **Record** which macOS. In a second
Terminal window, start a Local App that serves only a test page, and leave it
running until the end of step 4:

```shell
d=$(mktemp -d) && echo portico-release-check > "$d/index.html"
python3 -m http.server 8787 --bind 127.0.0.1 --directory "$d"
```

`portals` installs the previous build and creates the Portals `release-check`
and `release-stopped`. Approve each sign-in URL it prints. Portal names are
published in Certificate Transparency logs, so keep them generic. `update` then
installs the candidate and checks that the service was replaced and that neither
Portal changed or needs a sign-in:

```shell
bash release-check.sh portals previous.dmg
bash release-check.sh update candidate.dmg
```

`update-without-portals previous.dmg candidate.dmg` checks only that the service
is replaced. On the runner it still gives a result when the tailnet does not work.
It does not replace the two commands above.

Now the same while turned off. In Settings click **Turn Off…** and **Turn Off**,
run the first command, click **Turn On**, and run the second:

```shell
bash release-check.sh update-turned-off previous.dmg candidate.dmg
bash release-check.sh turned-on
```

`turned-on` also starts `release-stopped`, checks that it kept its URL without a
sign-in, and stops it again.

**Record** whether macOS asked for approval again (**Unverified**).

**If it fails:** an unchanged service means updated installs keep running the
old one. A lost or signed-out Portal means updating destroys state. Both block
the release.

## 4. Public Access on a real tailnet

> [!WARNING]
> From here the test page becomes reachable by **anyone on the internet**. Serve
> nothing else on port 8787.

Before you start, make sure your tailnet policy does **not** grant Funnel to this
Portal's device
([Tailscale Funnel](https://tailscale.com/docs/features/tailscale-funnel)). Save
the current policy so you can restore it. Removing a grant also affects other
devices that use Funnel.

On the second tailnet device, start this and leave it running for the whole step.
It shows what your tailnet sees. Get the URL on the spare Mac with
`/Applications/Portico.app/Contents/Helpers/portico url release-check`, and keep
it private.

```shell
url=https://…
while sleep 5; do
  echo "$(date -u +%T) $(curl -sS -m 4 -o /dev/null -w '%{http_code}' "$url" 2>/dev/null)"
done
```

The script checks what the internet sees from the spare Mac, and refuses if that
Mac is on a tailnet. To tell "private" from "offline" it also fetches a page from
`www.apple.com`. Its `UTC` lines show where to look in the loop.

```shell
bash release-check.sh public-blocked
```

Now grant Funnel to the device in the tailnet policy, then:

```shell
bash release-check.sh public-enable
bash release-check.sh public-restart
```

`public-enable` waits up to 30 minutes for public DNS and prints the delay. An
earlier failed lookup can be cached and add to it. **Unverified:** how long a
policy change takes to reach the node; if it is still Blocked, wait a minute and
run it again.

Restart the Mac, log in, start the Local App again (the commands in step 3) and
do **not** open Portico. Then:

```shell
bash release-check.sh public-after-reboot
bash release-check.sh public-stop-start
bash release-check.sh public-private
```

**Expected in the tailnet loop:** 200 the whole time, except while the service or
the Mac restarts, and while the Portal is stopped, when it must fail. If it never
failed while stopped, or does not return to 200, the step fails.

Then remove both Portals (type `yes` for each), restore your tailnet policy,
delete their devices in the Tailscale admin console, and stop the loop and the
Local App:

```shell
p=/Applications/Portico.app/Contents/Helpers/portico
$p remove release-check --wait
$p remove release-stopped --wait
```

**If it fails:** make the Portal private first, with `$p make-private
release-check`. A Portal that the internet reaches while Blocked is exposed
without saying so. A tailnet device that cannot reach a Blocked Portal means the
private fallback is broken. Any failure from `public-restart` on means public
exposure does not follow what you asked for, or is not restored. All of these
block the release.

## 5. Launch at Login

Launch at Login only opens the app. The background service starts at login by
itself. Use an install from step 1.

Open Portico, open Settings from the menu bar item and, under **Startup**, click
**Enable Launch at Login**. If macOS needs approval, allow Portico in Login
Items. **Record** the status Portico shows. Then run this, log out and in without
opening Portico, and run it again:

```shell
bash release-check.sh login-item on
```

Open Portico, click **Disable Launch at Login**, **record** the status, and do
the same:

```shell
bash release-check.sh login-item off
```

**If it fails:** **Unavailable** means macOS cannot resolve this copy, usually
because there are several. With one copy, a login item that shows **On** but
does not open the app means #87 is not fixed.

## 6. Upgrade your real install

> [!WARNING]
> **This cannot be undone once a Portal has run.** On first launch the service
> replaces `installation-v4.json` and `installation-v5.json` with a guard marked
> immutable, so v0.0.2 can neither load nor save. It keeps copies of the old
> records in `service/guard/originals/`, leaves the old `tsnet/` directories
> alone and runs on copies of them. There are two exceptions: **Remove**, and
> signing a Portal in to a different tailnet, which Portico rejects. Both delete
> every copy of that Portal's identity, including the old one. The documented
> [manual recovery](service-lifecycle.md#recovery-and-downgrade-macos) applies
> only if nothing changed after the upgrade, which in practice means no Portal
> started.

Go on only if steps 1 to 5 passed. The script has no command for this: its
`upgrade` commands refuse any Mac but a GitHub-hosted runner, so type these
yourself.

1. Keep the old installer:

   ```shell
   gh release download v0.0.2 --repo chrisbanes/portico \
     --pattern Portico-0.0.2.dmg --dir ~/Downloads
   ```

2. With v0.0.2 running and the Portal enabled, record the node ID hash and HTTPS
   status as in Milestone M step 1.
3. Quit it. Both `pgrep` commands must print nothing.

   ```shell
   osascript -e 'quit app id "dev.chrisbanes.Portico"'
   pgrep -x Portico; pgrep -x portico-helper
   ```

4. List your copies. Extra copies are the likely cause of #87; removing them is
   your decision.

   ```shell
   mdfind "kMDItemCFBundleIdentifier == 'dev.chrisbanes.Portico'"
   ```

5. Back up the data:

   ```shell
   ditto ~/Library/Application\ Support/Portico ~/Portico-before-service
   ```

   It contains your Portals' private keys: keep it on this Mac and delete it when
   you are satisfied. Restoring it is **not** a supported or tested downgrade.
6. Replace the app, from the folder that holds `candidate.dmg`. Its hash must be
   the candidate's from step 0.

   ```shell
   shasum -a 256 candidate.dmg
   m=$(mktemp -d)
   n=$(mktemp -d /Applications/.portico-upgrade.XXXXXX)
   hdiutil attach -readonly -nobrowse -mountpoint "$m" candidate.dmg &&
     codesign --verify --deep --strict "$m/Portico.app" &&
     spctl --assess --type execute "$m/Portico.app" &&
     ditto "$m/Portico.app" "$n/Portico.app" &&
     mv /Applications/Portico.app "$n/old.app" &&
     { mv "$n/Portico.app" /Applications/Portico.app && echo installed ||
       mv "$n/old.app" /Applications/Portico.app; }
   hdiutil detach "$m"
   test -d /Applications/Portico.app && rm -rf "$n"
   ```

   **Expected:** `installed`. Without it, do not go on: your old app is still in
   `/Applications`, or, if it is not, in the `.portico-upgrade` folder there.

7. Open it. **This is the step that converts your data.** Allow it in Login Items
   if macOS asks.

   ```shell
   open /Applications/Portico.app
   ```

8. Check the Portal and the conversion:

   ```shell
   p=/Applications/Portico.app/Contents/Helpers/portico
   $p list
   $p status <portal>
   cd ~/Library/Application\ Support/Portico
   ls -lO installation-v4.json installation-v5.json
   cat installation-v4.json; echo
   test -f service/manifest.json && echo committed
   ```

   Do not paste the `status` output anywhere.

   **Expected:** both files show `uchg`, the `cat` prints
   `{"version":2147483647,"porticoServiceGuard":1}`, the last line prints
   `committed`, the Portal is `online` with the same Assigned Name and URL,
   without signing in, and `Public access` is `private`. The node ID hash and
   HTTPS status are unchanged.
9. Run `osascript -e 'quit app id "dev.chrisbanes.Portico"'`. **Expected:** the
   second device still gets the same status from the Portal. Log out and in, and
   check again.
10. Check Launch at Login as in step 5, with `pgrep -x Portico` after each login
    in place of the script: a process ID after **Enable**, nothing after
    **Disable**.

**Record:** "unchanged" or "changed" for the hash and URL, the status codes, and
whether the Portal stayed up after quit.

**If it fails:** do not reopen v0.0.2 or delete anything. **Previous Portico
still running:** quit the other copy, then quit and reopen Portico. **Saved
configuration unavailable**, or a changed or signed-out Portal: keep the backup,
turn off the background service, and follow the manual recovery linked above.

**Homebrew.** If v0.0.2 came from the cask (`brew list --cask portico`), Homebrew
still records 0.0.2. Leave the cask alone until the release is published.
**Unverified:** how `brew upgrade` handles the replaced app.

## Start over

For a spare Mac where `register` refuses to continue, or before running it with
another candidate. First click **Turn Off** in Settings if Portico still opens,
and **Disable Launch at Login** if it is on. Remove any test Portals and delete
their devices in the Tailscale admin console.

> [!CAUTION]
> This deletes Portico, its data and its keys for good. Run it only on the spare
> Mac. The script's marker does not prove the data is disposable, because v0.0.2
> may have been installed since. So the commands also stop if they find a v0.0.2
> record, converted or not.

```shell
d=~/Library/Application\ Support/Portico
real=$(grep -L porticoServiceGuard "$d/installation-v4.json" "$d/installation-v5.json" 2>/dev/null
  ls "$d/service/guard/originals" 2>/dev/null)
if [ -n "$real" ]; then
  echo "STOP: this Mac holds real Portico data"
elif test -d ~/Library/Application\ Support/portico-release-check; then
  launchctl bootout gui/$(id -u)/dev.chrisbanes.Portico.Service
  osascript -e 'quit app id "dev.chrisbanes.Portico"'
  chflags -R nouchg ~/Library/Application\ Support/Portico
  rm -rf /Applications/Portico.app ~/Library/Application\ Support/Portico \
    ~/Library/Application\ Support/dev.chrisbanes.Portico \
    ~/Library/Application\ Support/portico-release-check
  defaults delete dev.chrisbanes.Portico
fi
```

Errors from parts that are already gone are fine. If it prints `STOP`, or
`register` still refuses, erase that macOS install, after saving any data you
want from it.

## After publishing

The workflow built a new DMG, so check that one:

1. `gh release download v<version> --repo chrisbanes/portico --pattern '*.dmg'`,
   then `./Scripts/verify-release-artifact.sh <version> arm64
   Portico-<version>-arm64.dmg`.
2. Confirm the release targets the commit you qualified:
   `gh release view v<version> --repo chrisbanes/portico --json targetCommitish`.
3. Repeat step 1 with it on a clean install.
4. Remove the "not in a release yet" notes about Public Access in the README and
   on the website.
