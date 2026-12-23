# MyNotch

A small, free app that puts the MacBook notch to work. Written in Swift, with no accounts and no tracking.

![MyNotch open on a MacBook, showing the music player](docs/preview.jpg)

*Illustration of the app. The real thing may differ slightly.*

## What it does

- **Music:** shows the song playing in Chrome, Safari, Spotify or Apple Music, with controls and a progress bar
- **Notch light:** a glow around the notch in the colours of the song's picture
- **Clock and timer:** 5, 15 and 25 minute timers, weather and battery
- **To do and meetings:** opens two minutes before a calendar meeting, with a Join button for Zoom, Google Meet, Teams and Webex
- **Trending:** what people are searching for on Google in the UAE or India
- **Client sites:** checks your ERPNext/Frappe sites every five minutes and warns you when one goes down
- **Voice typing:** press Control + Option + V, speak, and press it again. Speech is recognised on your Mac
- **Copy text from the screen:** press Control + Option + T and drag over any text
- **Coding assistants:** shows what Claude Code and Codex are doing
- **Lock screen:** a small view-only notch while your Mac is locked (experimental)

## What you need

- A MacBook with a notch
- macOS 14 or later. It has only been tested on a MacBook Air with macOS 27.3
- Apple's free Command Line Tools. The installer offers to install them if they are missing

## Install

```bash
git clone https://github.com/Jishnu-Epics/my_notch.git
cd my_notch
bash install.sh
```

The script builds the app on your Mac and puts it in `~/Applications`. Then move the pointer to the notch.

To update, run `git pull` and then `bash install.sh` again. macOS may ask for permissions again after an update.

## Permissions

macOS asks for each one when you first use the feature. You can say no, and the rest still works.

| Permission | Used for |
| --- | --- |
| Control Google Chrome | Finding the YouTube tab, to show the video's picture |
| Control Spotify or Music | Getting Spotify's cover picture, and starting playback |
| Calendar | Showing your next meetings |
| Microphone and Speech Recognition | Voice typing and spoken notes |
| Accessibility | Typing your words into other apps |
| Screen Recording | Copying text from the screen |

## Privacy

Your tasks, notes and voice stay on your Mac. MyNotch connects to the internet only for:

- Weather, from open-meteo.com, using your chosen city
- Trending searches, from Google, when you open that tab
- Song pictures, from YouTube or Spotify
- The client sites you add, and an Apple test page to check that you are online

## Good to know

- Song details, music controls and the lock screen view use private parts of macOS. A macOS update could break them.
- Voice typing uses your Mac's language if it works offline, otherwise English.

## Uninstall

Quit MyNotch from its menu bar icon, then delete `~/Applications/MyNotch.app`. Spoken client notes are kept in `~/MyNotch Notes`.
