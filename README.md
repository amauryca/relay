# Relay

Relay mirrors an iPhone’s screen and game audio over Wi-Fi to a dedicated Mac window for streaming in OBS or Meld. The window follows the phone between portrait and landscape, and the receiver controls stay out of the capture.

**[Download Relay 2.7.1 for Apple Silicon](https://github.com/amauryca/relay/raw/refs/heads/main/downloads/Relay-2.7.1.zip)**

## Getting started

1. On an Apple Silicon Mac, unzip the download and open Relay. The app is ad-hoc signed. You can also build it from the source below.
2. Install [Homebrew](https://brew.sh) and Apple’s Command Line Tools if needed. Click **Set up wireless receiver** in Relay. Setup installs GStreamer and builds [UxPlay](https://github.com/FDH2/UxPlay) v1.73.7.
3. Put the iPhone and Mac on the same Wi-Fi network. Select **Smooth motion** for gameplay and click **Start receiver**.
4. On iPhone, open **Control Center → Screen Mirroring → Relay**. If prompted, enter the password shown in the Mac control window.
5. Capture **Relay • iPhone** in your streaming app. In OBS, use **macOS Screen Capture → Window Capture** with audio enabled. In Meld, add a **Display Capture** layer and its associated audio track.

## Current testing

This is an early build tested with Fortnite on an Apple Silicon Mac. Smooth motion requests up to 60 fps. Relay shows incoming fps and, when macOS provides the data, frames dropped by the display. Wireless playback can still hitch. The 190 ms playback buffer adds delay, so play from the phone screen when timing matters.

For feedback, include your Mac chip, macOS version, iPhone model, streaming app, and whether the hitch appears in the Relay window or only in the recording. For audio feedback, mention whether sound is early or late.

## Building from source

Install Apple’s Command Line Tools and the Homebrew packages `gstreamer` and `pkgconf`. Run `bash build.sh` from this repository. The compiled app is written to `build/Relay.app`.
