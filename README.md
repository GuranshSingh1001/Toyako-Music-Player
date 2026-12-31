# Toyako
<p align="left">
  <img src="https://ik.imagekit.io/GuranshSingh/Toyako%20Music%20Player%20/toyako-icon.png?updatedAt=1797867546738" alt="App Icon" height="168">
</p>

**Toyako is a native, offline-first music player for iPadOS.**

Built with SwiftUI and AVFoundation, Toyako is designed around a simple idea: your local music library should feel like a first-class music app without requiring a streaming service, account, or cloud library.

> Your music. Your device. No internet required.

**LiveContainer Source:**

[Add Toyako to LiveContainer](https://guranshsingh1001.github.io/Toyako-Music-Player/livecontainer.html)

```
https://raw.githubusercontent.com/GuranshSingh1001/Toyako-Music-Player/main/livecontainer-source.json
```

## Features
- Fully offline music playback
- Local music library stored and managed on-device
- Import music through the iPad Files app or Though the Toyako App
- Queue management
- LRC (including Enhanced LRC), TTML and Lyricsfile (YAML) lyrics support
- Opus (`.opus`) playback, mono and stereo
- Configurable lyric size, animation, and karaoke glow
- Romanization toggle for Japanese lyrics
- Recently played history
- Adaptive artwork-driven Now Playing ambience
- Audio quality information for the current track
- Persistent smooth track transition settings
- Background audio playback
- Shuffle and repeat controls
- Playback progress and seeking
- iPad-optimized layouts
- Native SwiftUI interface
- No user account required
- No music streaming service required
- No third-party cloud music library required

## Supported Music

Toyako is intended for music stored locally on the device or imported through the Files app.

Supported audio formats depend on the formats provided by Apple's AVFoundation framework and the capabilities of the current iPadOS version.

### Lyrics

Toyako supports timed **LRC** and **TTML** lyrics. TTML spans can be rendered as fine-grained karaoke units. The active lyric presentation can be customized from Settings.

## Offline by Design

Toyako is designed to keep the core music experience on the device. Playback and local-library functionality do not depend on an internet connection.

Toyako does not require:
- User accounts
- Cloud music storage
- A streaming subscription
- A remote music database
- Third-party analytics
- Online playback services

Your music library and playback remain local to the device.

## Interface

Toyako includes dedicated experiences for:

- **Home** — access your local music library and categories
- **Albums** — browse albums and open album details
- **Artists** — browse music by artist
- **Playlists** — create and manage playlists
- **Queue** — view and manage the current playback queue
- **Mini Player** — control playback without leaving the current screen
- **Now Playing** — artwork, track information, progress, lyrics, and playback controls

The interface is built specifically for iPad and supports portrait and landscape orientations.

## Automatic Artist Artwork

Toyako can optionally download artist artwork from the internet and cache it locally. This feature is **off by default** because artist names are sent to online metadata services when artwork is requested. When enabled, Toyako tries **Deezer**, then **iTunes**, then **Wikidata / Wikimedia Commons** as fallbacks. Artist names are normalized to improve matching, and common multi-artist metadata such as `Aki Toyosaki, Yoko Hikasa, Satomi Sato` is split into individual artist entries.

You can enable or disable it in **Settings → Artist Artwork**. The same section also includes **Remove All Downloaded Artist Artwork**.

## Toyako Design System
The design system centralizes:

- Toyako accent color and semantic surfaces
- Screen spacing, control heights, corner radii, and artwork sizes
- Typography hierarchy for titles, sections, items, metadata, and actions
- Primary, secondary, icon, and small-action button styles
- Shared card/surface and section-header components

Screens should use these shared values and components instead of introducing new ad-hoc visual constants. This keeps Home, Tracks, Albums, Artists, Playlists, Queue, Settings, and shared playback surfaces visually coherent while still allowing immersive Now Playing-specific presentation where appropriate.

## Project Structure

```text
App/      App entry point, commands, Info.plist, bridging header, assets
Audio/
  Playback/  AVQueuePlayer + Opus coordinator (AudioEngineManager)
  Opus/      libopusfile + lock-free SPSC ring buffer + AVAudioSourceNode engine
  Lyrics/    LRC, TTML, and YAML Lyricsfile parsers
  Remote/    Local network remote control server
Models/
  Core/         Track/playlist models, audio format info, release notes
  Library/      Local library indexing and smart search
  Lyrics/       Japanese lyric mapping / romanization
  Persistence/  Preferences and unified cache
  Appearance/   Theme and artwork palette helpers
UI/
  Root/          ContentView, HomeView, SettingsView, WhatsNewView
  Player/        NowPlayingView, MiniPlayerView, QueueView, lyrics & volume views
  Library/       Albums, Artists, Songs, Folders, Playlists
  Artwork/       Artwork loading and optional artist artwork lookup
  DesignSystem/  Tokens, adaptive glass, ambient bleeding background
  Shared/        Reusable pickers and helpers
```

