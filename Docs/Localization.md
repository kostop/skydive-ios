# Interface languages

In **Settings → Language**, choose **Follow System**, **简体中文**, or **English**.
The choice is saved in Skydive’s own preferences, takes effect immediately, and does not change the language of iOS or other apps. Switching languages does not restart a connection, reset account data, or rewrite conversation history.

## What is localized

The app, on-device feedback, pairing and local errors use the selected language. Live Activities store the presentation language when a new activity is created so the extension can use it without a shared App Group; older activities without this field use their normal system language.

Permission alerts, Siri, and shortcuts metadata are presented by iOS, so they may use the iPhone’s language even when a different one is selected in the app. The OAuth provider, system-generated errors, original replies, and user input are not translated by this project.

## Maintaining translations

- Edit the standard `en.lproj` and `zh-Hans.lproj` resources under `Examples/CellUseDemo`, `Examples/SkydiveActivity` and `Templates/EmbeddedTunnel`. Use `Localizable.strings` for the interface, `InfoPlist.strings` for extension names and permission explanations, and `AppShortcuts.strings` for Siri phrases. Preserve format arguments and the Siri `${applicationName}` token.
- Let SwiftUI localize static view labels. For dynamically constructed display strings, use Foundation’s native `String(localized:…, bundle: .skydive, locale: .skydive)` to respect the selection while keeping compiler extraction. Never replace protocol values, stored diagnostic keys, or user content with translated strings.
- Run `swift test`. After an iPhone Debug build with localizable string emission enabled, run `python3 Scripts/check-localization.py .build/DerivedData` to compare packaged resources, format arguments, and Xcode-extracted keys. A full language-switch smoke test should cover changing to Chinese, changing to English, and relaunching in each mode.
