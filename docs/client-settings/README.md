# Agent client settings on macOS

These are native SwiftUI views captured in AppKit windows. Client versions,
account status, available updates and transfer data come from test fixtures.
The capture run leaves installed tools and accounts untouched.

[Installed clients](clients.png) · [Catalog](catalog.png) · [Add a custom client](custom.png)

![Installed clients](clients.png)

## Install and update

[Install an ACP client](install.png) · [Update Codex](update.png) · [Download progress](progress.png)

![Download progress](progress.png)

## Accounts

Choose **Manage → Switch Account** to see the default login and saved profiles. **Sign In** appears when
there is no default login and no saved profile. **Default**
uses your original CLI settings. **Add Account** saves the new profile after
sign-in. **Manage Accounts** lets you switch or sign out of one profile.

[Open dropdown](account-dropdown.png) · [Manage accounts](accounts.png) · [Add account](add-account.png)

![Codex account dropdown](account-dropdown.png)

![Codex accounts](accounts.png)

![Add a Codex account](add-account.png)

## Sign-in options

[OpenCode sign-in](sign-in.png) · [Antigravity sign-in](antigravity.png) · [Codex sign-out](sign-out.png)

![OpenCode sign-in](sign-in.png)

## Reproduce the screenshots

The AppKit captures cover the sheets and lists. The open native menu needs a window capture. Run the following from the repository root in a logged-in macOS session.

```sh
RXAGENT_SCREENSHOT_DIR="$PWD/docs/client-settings" swift test --filter ClientSettingsTests
```
