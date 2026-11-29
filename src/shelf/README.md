# Shelf

Your own decrypted App Store, split across two devices.

- `ipad/`: the Sileo package for a jailbroken iPad (iOS 15, Dopamine rootless).
  - `shelfd` is the background daemon. It asks the iPad's App Store to download a requested app, decrypts every binary with `mremap_encrypted` without launching the app, zips it, and uploads it to a release in your **private** GitHub repo along with `catalog.json`.
  - `ShelfHooks.dylib` lets apps that need a newer iOS download and install.
  - Settings → Shelf is where you connect GitHub, add apps, and pick from Popular.
- `phone/`: `Shelf.ipa`, the App Store-style app for your phone (install with a sideloader). It browses the catalog, requests apps, and hands downloaded IPAs to your sideloader.
- `shared/SHPopular.h`: the built-in Popular list (bundle IDs).

Personal use: the catalog repo must be private, and both sides refuse a public one.

Build: `ipad/build.sh` and `phone/build.sh` (need clang + lld, an iOS SDK in `$SDK`, `ldid`, and Theos headers in `$THEOS` for the Settings pane).
