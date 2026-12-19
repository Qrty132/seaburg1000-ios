# Seeburg 1000 for Legacy iOS

Standalone native iOS streaming client for the **Seeburg 1000** Background Music Library (`http://server10.reliastream.com/proxy/seeburg?mp=/stream`), built for classic iPhone, iPod Touch, and iPad hardware without `UIWebView` overhead.

![Seeburg 1000 16 RPM record player](https://seeburg1000.com/wp-content/uploads/2015/03/Seeburg-1000-16-RPM-Record-Player-Metal-case-open.jpg)

## Credits & Attribution
- **Original Website & Stream:** [seeburg1000.com](https://seeburg1000.com/) (Seeburg Music Library, Inc.) — all broadcast programming, copyrights, and stream availability belong to their respective owners.
- **Unofficial Client:** Built by Evan (`Qrty132`). This project is not affiliated with or endorsed by Seeburg 1000 or Seeburg Music Library, Inc.

## AI Disclaimer
Code, Theos build targets, metadata, and documentation in this repository were drafted/refactored with AI assistance and verified through local builds. Please review changes and test on your target device before redistributing `.ipa` files.

## Metadata
- **Bundle ID:** `com.epic994.seeburg1000`
- **Author:** Evan (`Qrty132`)
- **License:** MIT (see `LICENSE`)
- **Packaging:** `.ipa` via Theos `make ipa FINALPACKAGE=1` (requires AppSync Unified or compatible sideloading on jailbroken devices)

## Branches
- `main` — iOS 5.0+ (`armv7`, ARC): `AVPlayer`, `CADisplayLink` GIF frame streaming, pre-sliced `stripes.png`, `SCNetworkReachability` backoff, ICY `timedMetadata` titles, Retina icons, and `MPNowPlayingInfoCenter` Lock Screen artwork.
- `ios3-armv6` — iOS 3.0+ (`armv6`, MRC): `CFNetwork` + `AudioFileStream` + `AudioQueue`, inline ICY `StreamTitle` parsing, and pre-extracted PNG record frames (`record_delays.plist`).
