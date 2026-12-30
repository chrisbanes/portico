# Release checklist

Manual acceptance of one signed candidate build: signed service registration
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

The expected results come from the code and its tests; this checklist has not
been run yet. Anything marked **Unverified** is something the code cannot
settle: record what you see instead of treating a difference as a failure.

## Before you start

You need:

- the Mac you build on, with the release credentials;
- a disposable macOS 26 install and a disposable macOS 27 install (a VM or a
  spare Mac) with no Portico on it. A second user account on your own Mac is not
  enough, because it shares `/Applications`;
- your Mac with the real v0.0.2 install;
- admin access to your tailnet, with MagicDNS and HTTPS certificates on;
- a second device on the tailnet, and a device that is **not** on it (for
  example a phone on mobile data with Tailscale off).

Record a pass or fail for each step, with the macOS version
(`sw_vers -productVersion`). Never record tailnet names, Portal URLs or Assigned
Names, IP addresses, node IDs, sign-in URLs, keys, tokens, host names or user
names. `portico status`, the diagnostics report and screenshots contain some of
these, so redact them before sharing.

### What this checklist cannot cover

- **The published DMG is not the one you test.** The **Publish release**
  workflow builds again from `main`. There is no supported way to publish a DMG
  you have already qualified. See [After publishing](#after-publishing).
- **Only `0.x.y` versions.** The workflow and the Fastlane lanes refuse `1.0.0`.
  Public Access is planned for 1.0, so releasing it as 1.0 needs a change to
  both first.
- **The first-launch Gatekeeper prompt.** A DMG you copy yourself is normally
  not quarantined. The build still runs `spctl --assess`.

## 0. Build the candidate without publishing

`fastlane mac build` builds, signs, notarizes, staples and verifies the DMG. It
uploads the DMG to Apple's notary service and publishes nothing. Do not use the
`mac release` lane or the workflow.

On a clean checkout of the commit you want to release, with Xcode 26.3, XcodeGen
and Ruby 3.3, and a Developer ID Application certificate in your keychain:

```shell
git fetch origin && git switch --detach origin/main
git status --porcelain          # must print nothing
git rev-parse HEAD
export GOTOOLCHAIN=go1.26.5     # the release workflow's Go version
export DEVELOPER_DIR=/Applications/Xcode_26.3.app/Contents/Developer
security find-identity -v -p codesigning   # needs "Developer ID Application"
bundle install

export APPLE_NOTARY_KEY_BASE64="$(base64 < /path/to/AuthKey_….p8)"
export APPLE_NOTARY_KEY_ID=…
export APPLE_NOTARY_ISSUER_ID=…

VERSION=0.0.3                   # an unpublished 0.x.y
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

- **Expected:** each build ends with `Portico release artifact verification
  passed`.
- **Record:** commit, version, Xcode version, both DMG hashes.
- **If it fails:** there is no candidate. The notary log is printed by the lane.

## 1. Register, survive quit, unregister (macOS 26 and 27)

This is the first gate in #134. Do all of it on the macOS 26 install, then on
the macOS 27 install.

Check that the machine is clean. Both commands must fail:

```shell
ls ~/Library/Application\ Support/Portico
launchctl print gui/$(id -u)/dev.chrisbanes.Portico.Service
```

1. Copy the candidate DMG to the machine, open it, drag Portico to Applications,
   eject the DMG and open Portico from Applications.

   **Expected:** the menu bar item and the Portico window appear. If the window
   says **Approval required**, choose **Open Login Items Settings** and allow
   Portico. **Record** whether macOS asked.
2. Choose either operational-support logging button. Then run:

   ```shell
   job=gui/$(id -u)/dev.chrisbanes.Portico.Service
   pid=$(launchctl print $job | awk '$1 == "pid" && $2 == "=" { print $3 }')
   echo $pid
   lsof -a -p "$pid" -d txt -Fn | grep '/portico-service$'
   ```

   **Expected:** a process ID, and a path inside
   `/Applications/Portico.app/Contents/Helpers/`. Under **Settings** >
   **Background Service**, **Status** is **Connected**.
3. Choose **Quit Portico** from the menu bar item, wait 30 seconds, and run:

   ```shell
   pgrep -x Portico                 # prints nothing
   launchctl print $job | grep -E 'state =|pid ='
   /Applications/Portico.app/Contents/Helpers/portico list
   ```

   **Expected:** the same process ID, `state = running`, and `No Portals.`
4. Open Portico, open **Settings** (⌘,) and under **Background Service** choose
   **Turn Off…**, then **Turn Off**.

   **Expected:** **Status** is **Turned off**, `launchctl print $job` fails and
   `pgrep -x portico-service` prints nothing.
5. Quit and reopen Portico. **Expected:** still **Turned off**. Choose **Turn
   On**. **Expected:** **Connected** again.

**If it fails**, the build cannot be released. For **Service could not be
registered** or **Service not running**, collect the system log, and redact it:

```shell
sudo /usr/bin/log show --last 10m --info --style compact --predicate \
  "process IN {'launchd', 'smd', 'backgroundtaskmanagementd', 'amfid', 'syspolicyd'} AND eventMessage CONTAINS 'dev.chrisbanes.Portico'"
```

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

Use one of the installs from step 1, with the candidate installed and the
service on. **Record** which macOS. Start a Local App that serves only a test
page (`python3` comes with the Xcode command line tools):

```shell
d=$(mktemp -d) && echo portico-release-check > "$d/index.html"
python3 -m http.server 8787 --bind 127.0.0.1 --directory "$d"
```

Install the previous build: quit Portico, open the previous DMG, drag Portico to
Applications, choose **Replace**, eject, and open it. Then create two Portals for
port 8787, `release-check` and `release-stopped`, choose **Authenticate** for
each, and once both are **Online**, **Stop** `release-stopped`. Portal names are
published in Certificate Transparency logs, so keep them generic.

1. Record the running service:

   ```shell
   job=gui/$(id -u)/dev.chrisbanes.Portico.Service
   launchctl print $job | grep 'pid ='
   shasum -a 256 /Applications/Portico.app/Contents/Helpers/portico-service
   defaults read dev.chrisbanes.Portico BackgroundServiceRegisteredIdentity
   ```

   **Expected:** the two hashes are equal.
2. Quit Portico (the process ID must not change), install the candidate the same
   way, and open it. Run the three commands again.

   **Expected:** a new process ID; both hashes equal each other and differ from
   step 1. `release-check` returns to **Online** with the same URL,
   `release-stopped` stays **Stopped**, and neither asks you to sign in.
   **Unverified:** whether macOS asks for approval again; record it.
3. **Turn Off…** the service, quit, install the previous build and open it.
   **Expected:** **Turned off**. Quit, install the candidate and open it.
   **Expected:** still **Turned off**. Choose **Turn On**.

**Record:** "replaced" or "not replaced", and whether both Portals kept their
state and URL.

**If it fails:** an unchanged process ID means updated installs keep running the
old service. A lost or signed-out Portal means updating destroys state. Both
block the release.

## 4. Public Access on a real tailnet

Use `release-check` from step 3, with the Local App still running. The page it
serves becomes reachable by **anyone on the internet**, so serve nothing else.
Replace `<url>` below with the Portal URL; `T` is the tailnet device and `P` is
the device off the tailnet.

```shell
curl -sS -o /dev/null -w '%{http_code}\n' <url>
```

On a phone, open the URL in a new private tab each time instead, so a cached
page cannot pass for a live one.

Before you start:

- Make sure your tailnet policy does **not** grant Funnel to this Portal's
  device ([Tailscale Funnel](https://tailscale.com/docs/features/tailscale-funnel)).
  Save the current policy so you can restore it. Removing a grant also affects
  other devices that use Funnel.
- Turn VoiceOver on (⌘F5).

1. **Private baseline.** The Portal page shows **Public Access: Private — Off**.
   **Expected:** `T` gets 200; `P` cannot connect.
2. **Confirmation.** Choose **Make Public…**. **Expected:** a warning that anyone
   on the internet with the URL can use the Portal and that tailnet policy does
   not protect public traffic. Choose **Cancel**: nothing changes.
3. **Blocked fallback.** Choose **Make Public…**, then **Make Public**.

   **Expected:** **Public — Publishing**, possibly too briefly to see, then
   **Public — Blocked**, with setup guidance, **How to set up Tailscale Funnel**
   and **Retry Public Access**. VoiceOver says "Public Access publishing for
   Portal “release-check”." (if Publishing is observed) and "Public Access
   blocked for Portal “release-check”." `T` still gets 200; `P` cannot connect.

   **If `P` can connect while Blocked**, the Portal is exposed without saying so:
   stop the release. If `T` cannot, the private fallback is broken.
4. **Without sight of colour.** With VoiceOver, move to the Public Access row,
   the sidebar status icons and the menu bar row. **Expected:** each says
   **Blocked**.
5. **Diagnostics.** Open **Diagnostics** (⇧⌘D) and choose **Copy Report**.
   **Expected:** no sign-in URL, key, request header or raw Funnel error. The
   service report lists Public Access mode (`public`), status (`blocked`), and
   fixed setup guidance, and the history lists the Portal's Public Access mode
   and status.
6. **Retry.** Grant Funnel to the device in the tailnet policy, then choose
   **Retry Public Access**. **Expected:** **Public — Enabled**, with the note
   on the Portal page explaining that Enabled means the public listener is set
   up, does not prove the internet can reach the Portal, and public DNS for a
   new name can take a while; VoiceOver says "Public Access publishing for
   Portal “release-check”." (if Publishing is observed) and "Public Access
   enabled for Portal “release-check”." **Unverified:** how long a policy change
   takes to reach the node; if it is still Blocked, wait a minute and retry.
7. **Same URL, both ways.** **Expected:** the Portal URL is the one from check 1,
   and `T` and `P` both get 200.
8. **DNS propagation.** Note how long after **Enabled** `P` first succeeds. The
   app keeps saying Enabled meanwhile: it reports that the listener is set up,
   not that the internet can reach it. **Record** the delay, or "not observed".
   An earlier failed lookup can be cached and add to the delay. If `P` still
   fails after 30 minutes, treat it as a failure.
9. **Restart of the service.**

   ```shell
   launchctl kickstart -k gui/$(id -u)/dev.chrisbanes.Portico.Service
   ```

   **Expected:** without clicking anything, **Public — Enabled** returns and `T`
   and `P` get 200.
10. **Restart of the machine.** Restart, log in, start the Local App again (the
    commands in step 3) and do **not** open Portico. **Expected:** `P` gets 200.
11. **Stop.** Open Portico and choose **Stop**. **Expected:** **Public — Off —
    Last Known**, VoiceOver says "Public Access off for Portal “release-check”.",
    and `T` and `P` both fail. Choose **Start**. **Expected:** **Public —
    Enabled** again without a new warning (VoiceOver may say "Public Access
    publishing for Portal “release-check”." before "Public Access enabled for
    Portal “release-check”."), and both get 200.
12. **Make Private.** Choose **Make Private**. **Expected:** **Private — Turning
    off** at most briefly, then **Private — Off**, and VoiceOver says "Public
    Access off for Portal “release-check”."; `P` cannot connect and `T` gets
    200. Restart the service as in check 9: it stays private.

Then restore your tailnet policy, remove both Portals, delete their devices in
the Tailscale admin console, turn VoiceOver off and stop the Local App.

**Record** each check as pass or fail, with HTTP status codes and "same URL" or
"different URL". **Any failure** in checks 9 to 12 means public exposure does
not follow what the app shows, or is not restored: it blocks the release.

## 5. Launch at Login

Launch at Login only opens the app. The background service starts at login by
itself, so look for the app and its menu bar item, not the Portals. Use an
install from step 1.

1. Eject every Portico DMG, then check there is one copy:

   ```shell
   mdfind "kMDItemCFBundleIdentifier == 'dev.chrisbanes.Portico'"
   ```

   **Expected:** only `/Applications/Portico.app`.
2. Open **Settings** > **Startup**. Note the **Launch at login** value, then
   choose **Enable Launch at Login** (or **Disable** first, if it is on).
   **Expected:** **On**, or **Approval required** with **Open Login Items
   Settings**; after allowing it, **On**.
3. Quit Portico. Log out, clearing the option to reopen windows, and log in.

   **Expected:** after a minute the menu bar item is there and `pgrep -x Portico`
   prints a process ID.
4. In **System Settings** > **General** > **Login Items**, remove Portico from
   the **Open at Login** list (not the background item, which is the service),
   then return to Portico's Settings. **Expected:** it no longer says **On**.
   **Unverified:** the labels in System Settings and which value Portico then
   shows; record it. Enable it again in Portico.
5. Choose **Disable Launch at Login**. **Expected:** **Off**. Quit, log out and
   in again. **Expected:** `pgrep -x Portico` prints nothing.

**Record** each status shown, and whether the app opened at each login.

**If it fails:** **Unavailable** means macOS cannot resolve this copy, usually
because there are several. With one copy, a login item that shows **On** but
does not open the app means #87 is not fixed; record the status text in it.

## 6. Upgrade your real install

> [!WARNING]
> **This cannot be undone once a Portal has run.** On first launch the service
> replaces `installation-v4.json` and `installation-v5.json` with a guard marked
> immutable, so v0.0.2 can neither load nor save. It keeps copies of the old
> records in `service/guard/originals/`, leaves the old `tsnet/` directories
> alone and runs on copies of them. The documented
> [manual recovery](service-lifecycle.md#recovery-and-downgrade-macos) applies
> only if nothing changed after the upgrade, which in practice means no Portal
> started.

Go on only if steps 1 to 5 passed.

1. Keep the old installer:

   ```shell
   gh release download v0.0.2 --repo chrisbanes/portico \
     --pattern Portico-0.0.2.dmg --dir ~/Downloads
   ```

2. With v0.0.2 running and the Portal enabled, record the node ID hash and HTTPS
   status as in Milestone M step 1.
3. Choose **Quit Portico**. Both `pgrep -x Portico` and `pgrep -x portico-helper`
   must print nothing.
4. List your copies with the `mdfind` command from step 5. Extra copies are the
   likely cause of #87; removing them is your decision.
5. Back up the data:

   ```shell
   ditto ~/Library/Application\ Support/Portico ~/Portico-before-service
   ```

   It contains your Portals' private keys: keep it on this Mac and delete it when
   you are satisfied. Restoring it is **not** a supported or tested downgrade.
6. Open the candidate DMG, drag Portico to Applications, choose **Replace**,
   eject, and open it. Approve it in Login Items if asked.

   **Expected:** the Portal reaches **Online** with the same Assigned Name and
   URL, without signing in, and shows **Private — Off**. The node ID hash and
   HTTPS status are unchanged.
7. Check the conversion:

   ```shell
   cd ~/Library/Application\ Support/Portico
   ls -lO installation-v4.json installation-v5.json    # both show uchg
   cat installation-v4.json; echo   # {"version":2147483647,"porticoServiceGuard":1}
   test -f service/manifest.json && echo committed
   ```

8. Choose **Quit Portico**. **Expected:** the second device still gets the same
   status from the Portal. Log out and in, and check again.
9. Open Portico and repeat checks 2, 3 and 5 of step 5 on this Mac.

**Record:** "unchanged" or "changed" for the hash and URL, the status codes, and
whether the Portal stayed up after quit.

**If it fails:** do not reopen v0.0.2 or delete anything. **Previous Portico
still running:** quit the other copy and choose **Retry Service**. **Saved
configuration unavailable**, or a changed or signed-out Portal: keep the backup,
turn off the background service, and follow the manual recovery linked above.

**Homebrew.** If v0.0.2 came from the cask (`brew list --cask portico`), Homebrew
still records 0.0.2. Leave the cask alone until the release is published.
**Unverified:** how `brew upgrade` handles the replaced app.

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
