# Seeburg 1000 for Legacy iOS

Native iOS streaming player for the Seeburg 1000 Background Music Library (`http://server10.reliastream.com/proxy/seeburg?mp=/stream`).

## Branches
- `main` — Universal iOS 5.0+ (`armv7`) build using `AVPlayer`, `CADisplayLink` frame-streamed GIF playback, `SCNetworkReachability` auto-reconnect, ICY `timedMetadata` track titles, and Retina icons/Lock Screen artwork.
- `ios3-armv6` — Legacy iOS 3 (`armv6`) port (in progress).

## Building an IPA

    make clean ipa FINALPACKAGE=1

Output: `packages/Seeburg1000.ipa` (install on jailbroken devices with AppSync Unified, Legacy iOS Kit, or an IPA installer).
