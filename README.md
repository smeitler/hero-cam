# Hero Cam

(Called Studio Recorder until 2026-11-23. The repo folder, bundle ID `com.ceohero.studiorecorder`, binary name, Keychain service and the investments `created_by` value keep the old name so permissions and history carry over.)

Menu-bar Mac app: one key opens a picker of every camera, screen and the mic; tick what you want and record. Each source saves as its own file in `~/Movies/Hero Cam/<date time>/`, all on the same clock so they line up in an editor. Camera and screen files carry the mic; `Voice.m4a` is the mic alone.

| Key | Does |
|---|---|
| F16 (or Control+Option+Command+R) | Open the picker. While recording: stop. |
| F17 | One-press: main camera + mic |
| F18 | One-press: voice only |
| F19 | Office switch: if any Kasa outlet is on, all go off; if all are off, all come on. Works while recording. |

| F14 | iPhone reaction: opens iPhone Mirroring, waits for its window, records it + its sound + the F17 camera(s) + mic. Also a button at the top of the picker and in the menu. |
| F15 (or Control+Option+Command+M) | Mark it: while recording, press right after a good moment. Never stops the recording. |

F15 marks are saved to `Marks.json` in the session folder (seconds from the start) and counted next to the menu-bar clock with a star. The auto-cutter makes one clip per mark first (ending just after the mark, covering the video line and the reaction), up to 10 clips. Made for doom-scroll reaction sessions: iPhone Mirroring window + camera + mic, headphones on. Check: `--selftest 7 F18 --mark-at 2,4.5`.

Click a window (top of the picker): the picker hides, the next click picks the window under the mouse (`Studio.windowID(at:)`, CGWindowList front-to-back), and the picker comes back with that window and its sound ticked. Gives up after 15 s. `--which-window` logs what is under the mouse.

F14-F18 stop a recording. F17 and F18 can be re-saved from the picker ("Save as one-press key"). Outlets F19 should leave alone are unticked under Set up lights.

After Stop: the app asks "What should happen to this recording?" with Show it in Finder and three choices. Keep it leaves it on the Mac, Delete it moves the folder to the Trash, Send to investments (with an optional "what should Claude make from it" box) uploads every file in the session folder (50 MB parts, any size) to the `studio-upload` Worker (`worker/`, its own deploy so investments deploys can't drop it; code shared with `investments-dashboard/functions/api/studio-upload.js`), which files it as a new social request in CEO Hero's Input list (R2 `client-uploads/ceohero/<request>/`). No does nothing. The upload key is the Pages secret `STUDIO_UPLOAD_TOKEN`; the Mac's copy is in the Keychain (service `com.ceohero.studiorecorder.upload`, account `investments`). Checks: `--send-test "<folder>"` uploads with no dialog, `--ask-test "<folder>"` shows the question.

Window / screen sound: on by default (picker, "Window / screen sound", with a live meter and "Hearing <app>"). A picked window records just that app's sound; a screen records everything the Mac plays (Hero Cam's own sounds left out). Saved as `Sound - <app>.m4a`, padded back to the recording's start so it lines up. While recording, a speaker next to the menu bar clock turns green when sound is coming in. Browser tabs can't be picked one by one: each window shows its front tab, so drag a tab out to its own window. `--selftest 5 F18 --with-window chrome` tests a window by app name.

Auto-cut: `autocut/autocut.py` runs every 5 minutes (launchd `com.ceohero.studioautocut`, `autocut/install.sh`, `--off` to stop). For each sent recording it transcribes the mic (whisper.cpp), has Claude (claude-opus-5-5, key from the repo `.env`) pick 1-4 shorts following Steve's note, renders them 9:16 with a headline and captions (screen over camera when both exist), saves them in `<recording>/Clips/`, and queues each in the investments approval queue as a held post, one per weekday 4pm MT. Nothing posts until someone approves it. Log: `~/Library/Logs/StudioAutocut.log`. `autocut.py --dry-run` shows the picks without rendering.

One voice at a time (auto-cut, Steve's rule 2026-11-23): on a call the mic and `Sound - ...m4a` both carry the remote voice ~65 ms apart, so playing both echoes. `one_voice_at_a_time()` builds ONE track that is at every moment either the mic or the call copy (call only while it talks alone; mic otherwise), with the call copy slid onto the mic's timing and 30 ms crossfades. Files are also lined up by real start time (`start_offsets()`).

ATEM sound: when the Blackmagic (ATEM Mini Pro ISO) camera is recorded and no window/screen sound is picked, the ATEM's own USB audio is saved as `Sound - ATEM.m4a` (`atemTap`), so a phone plugged into the ATEM by HDMI keeps its sound; the auto-cutter treats it like any Sound file. "Hear the ATEM sound" (picker + menu bar, on by default) plays it all the time Hero Cam runs, recording or not, out of the Mac's output (Scarlett headphones) through an AVCaptureAudioPreviewOutput. ATEM Fairlight inputs ship with sound Off: input 1 was switched On 2026-11-24. The Mac gets ONE ATEM picture: use its picture-in-picture to show phone + face together.

Phone drop folder: iCloud Drive > `Hero Cam Inbox` (on the iPhone: Share > Save to Files > iCloud Drive > Hero Cam Inbox). `Sources/Inbox.swift` checks it every 5 s; each finished video/audio/photo is moved to `~/Movies/Hero Cam/<date time> iPhone/`, videos renamed `Screen - iPhone ...` (iPhone screen recordings) or `Camera - iPhone ...` so the auto-cutter understands them. Menu: Show phone drop folder. A second folder, `Hero Cam Inbox - Cut It`, does the same and then sends the files to Claude (same as Send to investments), so the choice is made on the phone by which folder you save to. The upload key is read through `/usr/bin/security` so rebuilds never bring up a Keychain password box.

Lights: TP-Link Kasa over the local network (`Sources/lights.py`, needs `pipx install python-kasa`). The Kasa login is typed into the picker and kept in the Mac Keychain, never in this repo.

Build and install: `./build.sh` (signs with the Apple Development certificate so permissions survive rebuilds). Log: `~/Library/Logs/StudioRecorder.log`. Headless check: `open -a "Hero Cam" --args --selftest 5 ALL` (ALL = every camera + every screen + mic).

OBS: the OBS Virtual Camera shows in the picker as "OBS (with background)" and records at the OBS canvas size (4K if the canvas is 4K). If OBS is closed, the app opens it hidden with `--startvirtualcam`. If OBS is open with its virtual camera stopped, start it in OBS.
