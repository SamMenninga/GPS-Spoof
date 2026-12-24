# Elsewhere

Sets the GPS location of your iPhone, for every app. Starts in Stockholm; search, tap the map or type
coordinates to go anywhere else. Refreshes its own seven-day signature, so the computer is needed once.

Needs iOS 17.4 or later, Wi-Fi, and a free Apple Account.

## 1. Build the IPA

Create an empty repository on GitHub, then in this folder:

    git init -b main
    git add .
    git commit -m "Elsewhere"
    git remote add origin https://github.com/YOU/elsewhere-ios.git
    git push -u origin main

Open the Actions tab, wait for "Build IPA", and download the `Elsewhere` artifact. Unzip it once to get
`Elsewhere.ipa`. macOS runners are free for public repositories; on private ones they use up the monthly
minutes ten times as fast. The code contains nothing personal.

## 2. Install it (once)

1. Install `Elsewhere.ipa` with Sideloadly or iloader.
2. On the iPhone, trust yourself under Settings, General, VPN & Device Management.
3. Turn on Settings, Privacy & Security, Developer Mode, and restart.

## 3. Set it up (once)

Open the gear in the app.

1. **Loopback VPN.** Get Clash Mi, add the loopback profile, select it and turn it on.
2. **Pairing.** On iOS 27 tap Pair now and follow the text. On older versions open iloader on the computer,
   choose Manage Pairing File, export the file, send it to the phone and import it.
3. **Refresh.** Sign in with the same Apple Account that signed the IPA.

Pick a place and tap Set location. The first time after each restart it loads Apple's developer image
(a 20 MB download, kept afterwards).

## Refreshing

A free account signs apps for seven days. The app asks Apple for a new profile and installs it on its own
phone. It does this by itself in the last three days when you open it with the VPN on, or with Refresh now.

You need the computer again only if:

- the app already expired, because it can no longer open;
- the signing certificate was replaced, which happens when another tool revokes it, or after a year.

## Good to know

- Keep the VPN on and do not swipe the app away while a location is set. Stop brings the real one back.
  If it ever sticks, restart the iPhone.
- Only GPS changes. Websites still see the country of your internet connection.
- iOS marks simulated locations, so an app that checks for them can tell. Some games and services ban for it.
- Changing the passcode breaks the pairing. Pair again.
- Your password is stored in the iPhone's keychain and used only to sign in to Apple. Sign-in also needs
  device data from a helper server (`ani.iloader.app` by default), which never gets your email or password.

## How it is built

- `App/` is SwiftUI. `core/` is a small Rust library with a C interface (`core/include/elsewhere_core.h`).
- [idevice](https://github.com/jkcoxson/idevice) (MIT) talks to the phone's developer services through the VPN.
- [isideload](https://github.com/nab138/isideload) (MIT) signs in to Apple's developer portal.
- The developer image comes from [doronz88/DeveloperDiskImage](https://github.com/doronz88/DeveloperDiskImage).
- Icons are Font Awesome 6 Free (SIL OFL 1.1).

`cargo test` in `core/` runs the tests of the core.
