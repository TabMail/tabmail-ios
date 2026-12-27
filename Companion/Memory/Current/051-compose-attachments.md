<!-- COMPANION-CURRENT-NOTE-BEGIN -->
Every attachment menu (compose, a thread's chat, a new email's chat) asks `CameraPickerView.isAvailable` before it offers
Camera (2026-12-27, #1216): without a camera, UIKit ends the app when the picker is made ("Source type 1 not available").
Simulators have none: `CameraWithoutSourceUITests` (scheme TabMailScreenshots).
<!-- COMPANION-CURRENT-NOTE-END -->

### Compose Attachments
- `DraftAttachment` (filename, mimeType, data) in `DraftMessage.swift`
- ComposeView: bottom-right `Menu` with `PhotosPicker`, file importer (`.item`), camera (`CameraPickerView`)
- IMAP send: `DraftAttachment` → SwiftMail `Attachment(filename:mimeType:data:)` → `Email(... attachments:)` — SwiftMail `constructContent()` handles MIME multipart
- Gmail send: `buildMIMEMessage(draft:)` produces `multipart/mixed` with base64 attachment parts, base64url-encoded for `messages/send` API
- `CameraPickerView.swift`: `UIImagePickerController` wrapper via `UIViewControllerRepresentable`
- `NSCameraUsageDescription` in `Info.plist` for camera access
