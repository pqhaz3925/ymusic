# CarPlay Audio

The [CarPlay project](../ios/carplay.yml) extends the iPhone project. Both variants use the same bundle ID, account, player and queue. Installing one replaces the other. The ordinary iPhone build omits the car scene and entitlement.

## Build and sign

Complete the [iPhone setup](../README.md) first. From the repository root, run `scripts/build-carplay.sh` to generate `ios/YaMusicCarPlay.xcodeproj`, compile the Release app for an iOS device and verify its scene registration and media files. The unsigned build cannot run on an iPhone.

For a signed development build, follow [Apple’s CarPlay provisioning instructions](https://developer.apple.com/documentation/carplay/preparing-your-ios-app-for-carplay-development). The profile must include the iPhone, the existing app ID and `com.apple.developer.carplay-audio`. Set `YM_TEAM_ID` in the untracked `local.env` and supply the installed profile’s name.

```sh
YM_CARPLAY_PROFILE="Your CarPlay development profile" scripts/build-carplay.sh
xcrun devicectl device install app --device "$YM_DEVICE" \
  ios/build/carplay/Build/Products/Release-iphoneos/YaMusic.app
```

Set `YM_DEVICE` to the phone’s UDID before installing. The ordinary `scripts/deploy-ios.sh` builds the phone-only project.

## Playback and motion

My Wave uses the tuning saved on the phone. The car also offers liked tracks, downloads, history, search, a like button and Up Next. A list shows up to 50 tracks and the queue shows up to 25 upcoming entries, subject to the vehicle’s lower limits. Selecting a library track queues the full collection.

[CarPlay audio templates](https://developer.apple.com/documentation/carplay/audio) own the screen. The station row uses a still image and the system playback indicator. For My Wave, the build offers [animated artwork](https://developer.apple.com/documentation/mediaplayer/providing-animated-artwork-for-media-items) to compatible system views. The silent eight-second H.264 loop uses the app’s Metal shader at 640 × 640 and 24 fps. The system decides where to display it. It has no live beat synchronization. Static wave mode omits the animation. The phone renderer sleeps when its scene is inactive.

## Checks on a parked vehicle

- Connect with the phone locked after first unlock. Start My Wave from the car, then check the phone and steering wheel controls operate the same queue.
- Search for an exact artist, open the artist and play a track. Open Up Next and select a later item. Check that Back returns through the existing stack.
- Test downloads without a network and try a disconnect and reconnect during playback. Check the current track, likes and queue remain in sync.
- Compare CPU, GPU and thermal state with the phone locked and unlocked. Check for audio gaps and delayed controls on both wired and wireless CarPlay. A successful build alone cannot establish head-unit performance.
