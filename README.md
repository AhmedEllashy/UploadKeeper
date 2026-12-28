<p align="center"><img src=".github/images/banner.svg" alt="UploadKeeper: background uploads for iOS that finish, even if your app crashes on the way" width="100%"></p>

<p align="center">
<img src="https://img.shields.io/badge/Swift-6-00463c" alt="Swift 6">
<img src="https://img.shields.io/badge/iOS-16%2B-00463c" alt="iOS 16 or later">
<img src="https://img.shields.io/badge/macOS-13%2B-00463c" alt="macOS 13 or later">
<img src="https://img.shields.io/badge/dependencies-none-00463c" alt="No dependencies">
<a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-00463c" alt="MIT license"></a>
</p>

iOS can upload files while your app is closed, but it only moves the bytes. Remembering what was queued,
retrying, refreshing expired links and matching results after a relaunch are left to you.

UploadKeeper does that part, with any server that accepts a file as the request body or as a form.

```swift
import UploadKeeper

let queue = UploadQueue(configuration: .init(identifier: "com.example.app.uploads"))

try await queue.start()   // early in every launch
try await queue.enqueue(fileAt: photo, to: UploadRequest(url: url), metadata: ["photoID": "42"])
```

Once `enqueue` returns, the file is safe. You can delete the original, and the app can crash.

> [!WARNING]
> **This is an early version.** It passes its tests on the iOS 27 simulator and on one iPhone 13 with
> iOS 26.4. It has not been tested against real S3 yet, and the API may change. Feedback is very welcome.

## Features

- **Survives crashes and restarts.** The queue and its own copy of each file are saved on the phone.
- **Retries by itself**, with growing waits, and respects `Retry-After`.
- **Fresh tokens and links** before each new request.
- **Forms** (`multipart/form-data`), built without loading the file into memory.
- **Continues part-way** on iOS 17 and later, if the server supports resumable uploads.
- **Faster uploads while the app is open**, if you turn it on.
- **Small.** About 1,100 lines of Swift, with no dependencies.

## Install

In Xcode, choose **File > Add Package Dependencies** and paste:

```
https://github.com/AhmedEllashy/UploadKeeper
```

Or add it to `Package.swift`:

```swift
.package(url: "https://github.com/AhmedEllashy/UploadKeeper", from: "0.1.0")
```

## Use it

### Show progress

<img src=".github/images/demo.png" alt="The demo app, with one upload at 79% and two finished" width="230" align="right">

```swift
for await uploads in await queue.changes() {
    self.uploads = uploads
}
```

Each `Upload` has a `status`, `fractionCompleted`, `lastFailure` and your own `metadata`.

### Let iOS wake the app when uploads finish

```swift
WindowGroup { ContentView() }
    .backgroundTask(.urlSession("com.example.app.uploads")) {
        await queue.processBackgroundEvents()
    }
```

### Control an upload

```swift
try await queue.cancel(id)  // stops it, deletes the copy
try await queue.retry(id)   // tries a failed one again
try await queue.remove(id)  // forgets it
```

<br clear="right">

### Send a form

```swift
let form = UploadForm(fileField: "photo", fileName: "cat.jpg", fileType: "image/jpeg", fields: ["album": "7"])
try await queue.enqueue(fileAt: photo, to: UploadRequest(url: url, form: form))
```

### Add tokens or presigned links

`prepare` runs before each new request. Add tokens here rather than in `UploadRequest.headers`, which are
saved to disk. With `prepare` set, 401 and 403 answers are retried too, so expired links are replaced.

```swift
let queue = UploadQueue(configuration: configuration) { request, upload in
    var request = request
    request.url = try await api.presignedURL(for: upload.metadata["photoID"])
    return request
}
```

Throw `PermanentUploadError` to give up. Any other error is tried again later.

### Upload faster while the app is open

```swift
var configuration = UploadQueue.Configuration(identifier: "com.example.app.uploads")
configuration.uploadsFasterWhileOpen = true
```

New uploads then run inside the app while it is open, and move to the background when the user leaves. In a
small test on an iPhone 13 over slow Wi-Fi, 50 MB took 16 seconds this way and 33 seconds as a background
upload (medians of 5).

It is off by default because of one trade-off: if the app **crashes while open**, those uploads stop until
its next launch. Create the queue as the app launches, so it notices when the app opens.

## What to expect

| Event | Result |
|---|---|
| App suspended, crashed or closed by iOS | The upload carries on, and the result is picked up later |
| User force-quits the app | iOS cancels the upload. It is sent again when the app is next opened |
| Connection fails, or the server answers 408, 425, 429, 500, 502, 503 or 504 | Retried with growing waits |
| Any other error answer | Marked as failed. The file is kept so `retry(_:)` works |

**Your server may receive a file twice**, for example if the connection drops just before its answer arrives.
Each attempt has the same `Idempotency-Key` header, so use it to ignore repeats.

**By default, an upload is marked as failed at its eighth failure.** The waits between them add up to about
4 minutes, so raise `retryPolicy.maxAttempts` if your server could be down for longer.

**Continuing part-way needs server support** for the
[resumable uploads draft](https://datatracker.ietf.org/doc/draft-ietf-httpbis-resumable-upload/). iOS 27 asks
for version 6 of it. With other servers, including S3, an interrupted upload starts from zero.

## How it works

The queue decides what happens next, and every other part has one job.

<img src=".github/images/parts.svg" alt="Your app talks to UploadQueue, which saves to disk and hands files to iOS, which sends them to your server" width="100%">

Each attempt is saved **before** it is handed to iOS and carries the upload's ID and attempt number. After a
relaunch, the queue compares its records with what iOS is still running, and sends only what was lost.

<img src=".github/images/states.svg" alt="The six states of an upload: pending, uploading, waitingToRetry, completed, failed and cancelled" width="100%">

You can cancel any upload that is still pending, uploading or waiting.

<details>
<summary><strong>All settings</strong></summary>

| Setting | What it does | Default |
|---|---|---|
| `identifier` | Names the queue. Keep it the same in every version of your app | Required |
| `retryPolicy` | Failures allowed, waits, and which server errors to retry | 8 failures, first wait 2 s |
| `uploadsFasterWhileOpen` | Sends from the app while it is open | `false` |
| `allowsCellularAccess` | Allows uploads over mobile data | `true` |
| `isDiscretionary` | Lets iOS wait for good conditions, such as Wi-Fi and power | `false` |
| `idempotencyHeader` | The header that carries the upload's ID | `Idempotency-Key` |
| `recoveryGracePeriod` | After a relaunch, how long to wait for iOS's result before sending again | 5 s |
| `directory` | Where the queue is saved | Application Support |
| `sharedContainerIdentifier` | The App Group to use when uploading from an app extension | None |

</details>

## Try the demo

```bash
python3 Scripts/server.py
```

Open `Demo/Demo.xcodeproj`, run it in a simulator, add a file, press **Kill app**, then open it again.

## Tests

```bash
swift test
```

```bash
python3 Scripts/kill-test.py
```

The second command needs a booted simulator. It kills the demo app during real uploads and checks what the
server received. Pass the UDIDs of several booted simulators to run it faster.

<details>
<summary><strong>Run the tests on an iPhone</strong></summary>

Connect the iPhone by cable, turn on Developer Mode, and put it on the same Wi-Fi as your Mac. Sign in to
your team in Xcode's settings under Apple Accounts. `xcrun devicectl list devices` shows the phone's UDID.

```bash
python3 Scripts/kill-test.py --iphone UDID --team TEAMID
```

Keep the phone unlocked, and tap **Allow** when it asks about the local network. With a free team, you may
first have to trust the developer in Settings > General > VPN & Device Management. Add `--speed` to compare
uploading in the open app with uploading in the background.

If the command cannot sign in to your account, let Xcode do it once: create `Demo/Local.xcconfig` with your
team, open the project, choose your iPhone and press Run. Then use the command again.

```
DEVELOPMENT_TEAM = TEAMID
DEMO_ID_SUFFIX[sdk=iphoneos*] = .teamid
```

Some things need your hands. Unplug the cable, start a slow server, then enter the address it prints, without
`http://`, in the demo's **••• > Server address**:

```bash
python3 Scripts/server.py --lan --mbps 2
```

| Do this during a 200 MB upload | Expect |
|---|---|
| Lock the phone for two minutes | The upload is done, or nearly done, when you unlock it |
| Turn Wi-Fi off for 20 seconds, then on | The upload finishes without a tap |
| Swipe the app away in the app switcher, then open it | The upload starts again and finishes |

</details>

## Not there yet

- Tests of a locked phone, lost Wi-Fi and a force-quit on a real iPhone, and of real S3
- Continuing part-way with S3 multipart or tus servers
- Moving an upload back into the app when the user returns. It finishes in the background
- Limits on queue size: every file is handed to iOS straight away

## Contributing

Issues and pull requests are welcome. Reports from real apps, servers and iOS versions help most: say which
iOS version and server you use, and what the upload's `lastFailure` says.

## License

[MIT](LICENSE)
