# Install

Second Hand needs a Mac with Apple silicon and macOS 15 or later.

## Download

1. Download [Second-Hand-0.3.0.dmg](https://github.com/ben4mn/second-hand/releases/download/v0.3.0/Second-Hand-0.3.0.dmg) and open it.
2. Drag Second Hand into Applications.
3. Open it from Applications. macOS will block it: see [below](#macos-says-second-hand-not-opened).

## Homebrew

```sh
brew install --cask ben4mn/second-hand/second-hand
```

macOS blocks this copy too, the first time you open it.

## macOS says "Second Hand" Not Opened

The full message is: Apple could not verify "Second Hand" is free of malware that may harm your Mac or compromise your privacy.

You see it because this app isn't signed with a paid Apple developer certificate, so Apple hasn't checked it. The warning is fair. Only carry on if you trust this project. The [source code](https://github.com/ben4mn/second-hand) is open, and you can [build it yourself](../README.md#build-from-source) instead.

To open it anyway:

1. Click **Done**, not Move to Trash.
2. Open **System Settings**, then **Privacy & Security**, and scroll down to Security.
3. Next to "Second Hand" was blocked to protect your Mac, click **Open Anyway** and confirm.

Or, in Terminal:

```sh
xattr -dr com.apple.quarantine "/Applications/Second Hand.app"
```

That removes the "downloaded from the internet" mark from this one app. You don't need to turn off Gatekeeper, and you shouldn't.

## Check the download

```sh
shasum -a 256 ~/Downloads/Second-Hand-0.3.0.dmg
```

Compare the result with the `.sha256` file on the [release page](https://github.com/ben4mn/second-hand/releases/tag/v0.3.0). A match means the file arrived intact.

## First launch

The app asks for:

- **Screen Recording**, to see the screen.
- **Accessibility**, to move the pointer and type.
- **Input Monitoring**, so your own mouse and keyboard can interrupt it.
- **Microphone**, to talk to it (macOS 26 or later). You can leave it off and type. Speech is turned into text on your Mac; the first time, macOS downloads its speech model.

Then you pick a model and paste your API key. The key is kept in your Mac's Keychain.

## Updating

The first time you open a new version, macOS may block it again: open it the same way as [above](#macos-says-second-hand-not-opened).

Because the app has no Apple certificate, macOS treats each new version as a different app, and keeps the old version's permissions apart from the new one's. Turning a switch off and on in System Settings does not fix that. After an update the menu bar says how many permissions are needed. Click that line, or choose Permissions, and press Turn on for each one that is off: Second Hand clears its old entry and macOS asks again. If a row keeps waiting, a Fix button appears after 15 seconds and does the same. When a row says Restart needed, press Restart Second Hand. If macOS offers Quit & Reopen after Screen Recording, that works too: the app opens its permissions again when it comes back.

## Uninstall

Drag Second Hand from Applications to the Trash, or run `brew uninstall --cask second-hand`. Its logs are in `~/Library/Application Support/SecondHand`.
