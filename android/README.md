# VisitAdvisor for Android

The Android version of the VisitAdvisor visitor app (hands-free museum guide).
Not started yet; this folder holds it.

It should work like the iOS app in `ios/VisitAdvisorApp`:

- Offline venue download from the server (`/live/venues/{id}/package/…`), the
  same package format as iOS.
- On-device recognition (DINOv2-small, the same model as iOS) with the phone
  camera or Ray-Ban Meta glasses (Meta Wearables Device Access Toolkit for
  Android).
- The spoken guide: "This is … by …", the intro, the topic menu answered by
  voice, and "Now you are looking at …".
