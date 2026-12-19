# Seeburg 1000 for Legacy iOS

Standalone native iOS streaming player for the Seeburg 1000 Background Music Library (`http://server10.reliastream.com/proxy/seeburg?mp=/stream`).

## Metadata
- **Bundle ID:** `com.epic994.seeburg1000`
- **Author:** Evan (`Qrty132`)
- **License:** MIT (see `LICENSE`)
- **Packaging:** `.ipa` via Theos `make ipa FINALPACKAGE=1` (requires AppSync Unified or compatible sideloading on jailbroken devices)

## Branches
- `main` — iOS 5.0+ (`armv7`, ARC) using `AVPlayer`, `CADisplayLink` GIF frame streaming, `SCNetworkReachability` backoff, ICY `timedMetadata` titles, Retina icons, and `MPNowPlayingInfoCenter` Lock Screen artwork.
- `ios3-armv6` — iOS 3.0+ (`armv6`, MRC) using `CFNetwork` + `AudioFileStream` + `AudioQueue`, inline ICY `StreamTitle` parsing, and pre-extracted PNG record frames.
