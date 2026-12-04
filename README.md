# dejaVu

A Mac menu bar app that is always recording your screen, and keeps only the last few seconds or minutes. When something worth showing happens, you press one shortcut and the recent past is saved as a video file.

It is made for developers who test their apps by hand. A bug shows up, and a screenshot cannot show how you got there. With dejaVu you do not have to start a recording first and then try to make the bug happen again.

- Native Swift app. No Electron, no web view, no network access.
- Lives in the menu bar only. No Dock icon.
- Uses the Mac's hardware video encoder, so it is light on the CPU.
- Mac only. Needs macOS 14 or newer.

## How to use it

1. Start dejaVu. A clock icon appears in the menu bar.
2. The first time, macOS asks for the **Screen Recording** permission. Allow it in System Settings → Privacy & Security → Screen & System Audio Recording.
3. Click the icon and drag the slider to choose how many seconds to keep (0 to 300). At 0, recording is off.
4. When you want a clip, press **Control + Option + Command + C**, or click **Clip the Last … s** in the menu. You can change the shortcut in Settings.

The clip is saved as an MP4 file in `Movies/dejaVu` (you can pick another folder in Settings), shown in Finder, and copied to the clipboard, so you can paste it straight into a pull request or a chat. Both of those last two actions can be turned off in the menu.

## Choosing what to record

In the menu:

- **Record a Whole Display** records one full screen.
- **Record One Window…** dims the screen. The window under the mouse pointer lights up with a coloured frame and its name. Click to choose it. Esc cancels.
- **Record an Area…** dims the screen. Drag out a rectangle. Its size in points is shown while you drag. Esc cancels.
- **Show What Is Recorded** flashes a coloured frame around the display, window or area that is being recorded right now.

## Settings

**Settings…** in the menu opens a window with:

| Setting | Choices |
| --- | --- |
| Frame rate | 15, 30 or 60 frames per second |
| Size | Full size of the screen, or up to 2560, 1920 or 1280 pixels wide |
| Quality | Small files, Balanced, Sharpest |
| Format | H.264 (plays everywhere) or HEVC (smaller files) |
| Mouse pointer | Shown or hidden |
| The Mac's sound | On or off |
| Microphone | On or off, and which microphone (needs macOS 15 or newer) |
| Shortcut | Click the button, then press the keys you want for saving a clip |
| Clips folder | Click the button, then choose the folder where clips are saved |

Changing a video or audio setting, or what to record, restarts recording. The seconds recorded so far are thrown away.

## Build it

You need Xcode (or the Xcode command line tools) with Swift 5.9 or newer.

```sh
git clone https://github.com/bayshores/dejaVu.git
cd dejaVu
./scripts/build-app.sh
open build/dejaVu.app
```

To keep it, drag `build/dejaVu.app` into your Applications folder.

Run the tests with `swift test`.

**About signing.** macOS ties the Screen Recording permission to the app's code signature. The build script signs with the first signing identity in your keychain. If you have none, it signs "ad-hoc", and macOS will ask for the permission again after every rebuild.

## How it works

- [ScreenCaptureKit](https://developer.apple.com/documentation/screencapturekit) delivers screen frames and sound.
- Frames are compressed at once and written to disk as short movie files of about 4 seconds each, in `~/Library/Caches/dejaVu`. Files older than the slider's length are deleted. Memory use stays small, whatever the length.
- To make a clip, the files that cover the wanted seconds are joined and trimmed. The video is copied without compressing it again, so saving takes about a second.
- Sound is kept uncompressed in the buffer and is mixed into one AAC track when the clip is saved.

The code is in two parts: `Sources/DejaVuCore` (the buffer and the exporter, covered by tests) and `Sources/dejaVu` (the menu bar app).

## Privacy

Nothing leaves your Mac. The buffer is deleted when you quit dejaVu and when it starts. macOS shows its own screen recording indicator in the menu bar while dejaVu records.

## Known limits

- If you resize a window while it is being recorded, the picture is scaled to the window's old size until you choose the window again.
- A chosen window is forgotten when dejaVu restarts. It goes back to the main display.

## License

[GNU Affero General Public License 3.0](LICENSE)
