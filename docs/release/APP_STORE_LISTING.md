# App Store listing (iPhone and iPad)

For the first App Store version, 1.1.2. When the text changes in App Store
Connect, change it here too.

Keep it honest: every claim must be true of the iOS build being uploaded.

- No voice messages and no Talk: the iOS app has neither.
- No other mobile platform by name, in the text or the screenshots
  (App Review 2.3.10).
- No sync numbers from physical devices, and no "works on any phone".

## App information

| Field | Limit | Value |
| --- | --- | --- |
| Name | 30 | `LocalJam: Listen Together` (25) |
| Subtitle | 30 | `Music in sync over Wi-Fi` (24) |
| Bundle ID | | `dev.bimsina.localjam` |
| Primary category | | Music |
| Secondary category | | none (optional) |
| Price | | Free |
| Copyright | | `2026 Bibek Timsina` |
| Support URL | | https://localjam.bimsina.dev/support |
| Marketing URL | | https://localjam.bimsina.dev |
| Privacy policy URL | | https://localjam.bimsina.dev/privacy |

The app record exists (Apple ID 6851957825, SKU `localjam`, created
2026-12-25), so the name is taken by this app.

## Promotional text (170)

```
Turn the room into one sound system. Host a jam, share the code, and everyone nearby hears the same song at the same moment. No internet, no accounts, no ads.
```

## Keywords (100, commas, no spaces)

Apple advises against repeating words from the name, subtitle or category, and
asks for more than two characters per keyword.

```
party,speaker,queue,offline,nearby,share,audio,group,playlist,silent disco,headphones,host,aux,song
```

## Description (4000)

```
LocalJam turns the devices in a room into one sound system. One person hosts a jam and picks the songs; everyone nearby joins over the same Wi-Fi and hears the same thing at the same moment, in their own headphones or speaker.

No internet. No accounts. No servers. Everything happens between the devices in the room.

HOW IT WORKS
• Host a jam and add songs from your own audio files.
• Friends join by scanning the QR code, tapping the jam in Nearby, or opening a link you share.
• Playback stays in sync across every device, with small, gentle corrections instead of jumps.
• Friends without the app can listen too: the join link opens a listener page, served by your device, right in their browser.

A SHARED QUEUE
• Anyone you allow can add songs, reorder and skip.
• Every song shows who added it.
• Decide what guests can do: everything, songs and queue only, or just listen. Make someone a co-host, or remove a guest, at any time.

CHAT WITH THE ROOM
• Message everyone in the jam, including friends listening in a browser.
• Strong language is masked. Report a message or a person to the host, or block someone on your own device.
• Messages are never saved and are gone when the jam ends.

MADE FOR REAL ROOMS
• Music keeps playing while you use other apps.
• Past jams remember each session: what played, who added it and who was there.
• On iPad, the queue, people and chat sit right beside the player.

PRIVATE BY DESIGN
LocalJam collects no data. There are no accounts, no ads, no analytics and no tracking. Your music goes only to the devices in your jam, over your local network. Use it on networks you trust, such as your home Wi-Fi.

FREE AND OPEN SOURCE
LocalJam is MIT-licensed. Read the code, report issues or contribute at github.com/bimsina/localjam.

GOOD TO KNOW
• All devices need to be on the same network. Some public and office networks block devices from seeing each other.
• LocalJam plays audio files you have. It does not play songs from streaming services.
• Listeners in Safari cannot play Ogg Vorbis or Opus files.
• Only share music you have the right to share.
```

**What's New** is not available for an app's first version.

## Screenshots

`docs/release/app-store-assets/`: six for iPhone, in the required 1206 × 2622
and the optional 1320 × 2868, and five for iPad (2752 × 2064), in upload
order. See
[`app-store-assets/README.md`](app-store-assets/README.md).

## App Review information

Sign-in required: **no**. Contact name, email and phone are entered in App
Store Connect; they are not kept in this repository.

Notes (4000):

```
LocalJam plays the user's own audio files in sync on nearby devices over the local network. There is no account, no server and no in-app purchase.

TRY IT ON ONE DEVICE
1. Save any audio file to the Files app.
2. Open LocalJam, tap "Start a jam", choose the file with "Add songs", and start the jam.
iOS asks for Local Network access. Please allow it: it is how other devices find and join the jam.

TRY IT WITH A SECOND DEVICE
Any computer or phone will do. Tap the invite button at the top right of the jam and open the join link, or scan the QR code, on a device on the same Wi-Fi. The listener page opens in the browser, served by the host device, and plays in sync. With a second iPhone or iPad, the jam also appears under Nearby.
Both devices must be on the same Wi-Fi, on a network that lets devices reach each other. Guest networks often do not.

The QR code and link are created by each jam and work only on its local network, so we cannot supply a permanent sample code.

CHAT AND SAFETY
Chat exists only inside a jam, between people on the same local network. Messages are kept in memory and are gone when the jam ends.
- Filter: strong profanity and slurs are masked before a message is posted.
- Report and block are for guests, so join a jam hosted on another iPhone or iPad to see them: touch and hold a message, or use the "..." menu next to a person in People. Reports go to the jam's host. Blocking hides that person's messages on your device.
- The host moderates directly: the "..." menu next to a person removes them from the jam, and "Send messages" in People turns chat off for guests.
- Contact: Settings > Help and contact.

PERMISSIONS
- Local Network: to find, host and join jams.
- Camera: only to scan a jam's QR code. Joining also works with a link or from Nearby.
- Background audio: music keeps playing while the app is in the background.

LocalJam does not connect to, download from or convert music from any streaming service or website.
```

## Privacy answers

**Data Not Collected.** The app sends nothing to the developer or to any third
party. Songs, names and chat travel only between the devices in a jam, over
the local network. Same basis as [`DATA_SAFETY.md`](DATA_SAFETY.md).

Apple defines "collect" as sending data off the device in a way that lets the
developer or their partners access it. Treating device-to-device traffic as
not collected is our reading of that; Apple does not mention the case. The
answer is the owner's declaration.

## Age rating answers

- User-generated content: **yes** (chat, songs added by guests)
- Messaging and chat: **yes**
- Unrestricted web access, gambling, contests, advertising: **no**
- Violence, sexual content, drugs, medical, horror, profanity as app content:
  **none**

- Social media, shared location, parental controls, age assurance: **no**

App Store Connect calculated 4+ from these answers. It is overridden to
**13+**, because the Play audience is 13 and over.

## Other declarations

- **Encryption:** already answered in `Info.plist`
  (`ITSAppUsesNonExemptEncryption` is `false`).
- **EU trader status:** App Store Connect shows the developer as a non-trader
  for this app (seen 2026-12-25). It is the owner's declaration.
- **Content rights:** the owner declares it, under App Information.
- **Availability:** all 175 countries and regions, as on Play. China mainland
  asks for filings we do not have (security assessment, AI content, ICP).
- **Mac and Vision Pro:** the iPad app is not offered on either. Both were on
  by default and are off because the app has not been tested there.
- **Agreements:** a free app needs only the Free Apps Agreement.

## Before submitting

Entered in App Store Connect on 2026-12-25: everything above except the open
points here, with build 1.1.2 (4) attached. Nothing has been submitted.

- [ ] Review contact: name, phone and email, on the version page.
- [ ] App Privacy: publish the saved "Data Not Collected" answer.
- [ ] Content rights: answer the question under App Information.
- [ ] Support page: add a contact email. It offers only GitHub issues today,
      and App Review 1.5 asks for an easy way to make contact.
- [ ] Support and privacy pages: check that they describe the iOS app. The
      privacy policy lists iOS under "when released".
- [ ] Test on a real iPhone: background and locked playback, a phone call,
      Bluetooth, a jam over Personal Hotspot, two devices in sync.

The description leaves out lock-screen controls and the host's hotspot on
purpose (owner's decision, 2026-12-25).

## Mac, later

iPhone and iPad come first. Nothing below has been started.

- The Mac app can join this app record under the same bundle ID. Once both
  versions are approved that is permanent: Apple does not let one platform be
  removed from the record.
- Already in place: the sandbox, the local network and camera texts, the
  encryption answer, the icons, a universal build.
- Missing: App Store signing (the Mac build is signed ad hoc, with no team),
  `LSApplicationCategoryType` in `Info.plist`, Mac screenshots (16:10, up to
  2880 × 1800), and a full test pass on a Mac.
- The Mac app has no voice messages or Talk either.
