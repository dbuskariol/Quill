# Quill

Quill is a native snippet library and template editor for macOS 26. It brings reusable replies, custom macros, Zendesk message placeholders, TextExpander import, Markdown preview, and local revision history into one focused Mac workspace.

[![CI](https://github.com/dbuskariol/Quill/actions/workflows/ci.yml/badge.svg)](https://github.com/dbuskariol/Quill/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/dbuskariol/Quill)](https://github.com/dbuskariol/Quill/releases/latest)
![macOS 26](https://img.shields.io/badge/macOS-26%2B-111111?logo=apple&logoColor=white)

<img src="Design/Quill-Icon-1024.png" alt="Quill app icon" width="128">

![Quill’s native workspace with a welcome reply, Zendesk placeholders, and formatted Markdown preview](Documentation/Screenshots/library-workspace.png)

Screenshots show the current development build using a separate sample library. Click an image to inspect it at full resolution.

## Install

Quill requires macOS 26 or later.

1. Download the notarized DMG from the [latest release](https://github.com/dbuskariol/Quill/releases/latest).
2. Open it and drag Quill to Applications.
3. Open Quill from Applications to create, import, preview, and copy snippets.

For automatic expansion, open **Settings → Expansion**, choose applications, grant Accessibility and Input Monitoring, then enable expansion. If Quill is missing from Input Monitoring, use its + button and choose `/Applications/Quill.app`. The release includes a signed updater ZIP, checksums, and a provenance manifest.

## First launch

Quill’s short setup flow guides you through Accessibility and Input Monitoring, application scope, and whether expansion resumes when Quill opens. Permission requests happen only when you choose their setup buttons. You can select **Set Up Later** and keep using the library and copying; reopen setup from **Settings → General → Set Up Quill…** or Quick Actions.

Choose **Every Time Quill Opens** in Expansion settings and enable expansion once to keep it enabled after relaunch. Pause stops expansion until you explicitly enable it again. Launch at login is a separate optional choice.

![Quill’s concise native permission setup](Documentation/Screenshots/onboarding.png)

## Quick Actions

Press **⌘K** to search snippets, custom macros and app actions. Matches rank titles and abbreviations ahead of content, with recent items first when the search is empty. Filter by type, group, tag or favorites, or type `tag:email`, `group:"Customer Care"`, `type:macro` and `is:favorite`. Multiple search terms combine.

Use **↑/↓** to select, **Return** to run an action or copy, **⌘Return** to open a template in the library, and **Escape** to dismiss. Required fill-ins receive focus before copying. Markdown templates retain formatted, plain-text and Markdown copy options. Search runs off the main thread; recent history stores up to eight item identifiers, not replies or fill-in values.

![Quill’s native command palette with filters and a template preview](Documentation/Screenshots/quick-actions.png)

## A useful snippet library

Organize snippets into groups, mark favorites, and search titles, abbreviations, tags, and template content. The source-list sidebar keeps Snippets, Custom Macros, and Settings together; Settings opens inside the workspace from the bottom-left button or Command-comma.

Select a snippet, edit its source, preview the resolved reply, then save or copy. Drafts survive navigation and receive durable recovery checkpoints. Relaunch offers an explicit review of recovered edits. Validation errors explain what needs attention without preventing a snippet from being saved for later repair.

- Create snippets with Command-N and save with Command-S.
- Open Quick Actions with Command-K to find, fill, and copy a reply.
- Toggle favorites with Shift-Command-D and confirm deletion with Command-Delete.
- Manage groups beside the Groups heading, and edit tags alongside snippet metadata.
- Repeat the last copy from the app's in-memory clipboard payload.

See the [workspace and UX map](Documentation/UX_MAP.md) for feature placement and editing flows.


## Compose replies from reusable blocks

Custom Macros are named template blocks with their own editor, search, format, and history. Insert a macro with `{{macro:Signature}}` or another snippet with `{{snippet:;sig}}`. Blocks can contain dates, fill-ins, conditionals, and other blocks. Missing references, ambiguous abbreviations, and recursive cycles produce clear preview errors.

Type `{{` to open native completion, or continue with a partial name such as `{{ma`, `{{sni`, or `{{ticket.re`. The shared Insert menu uses the same catalog and inserts at the current cursor or selection, with native text undo.

| Need | Template example |
| --- | --- |
| Current date or time | `{{date}}`, `{{time}}` |
| Reusable block | `{{macro:Signature}}` |
| Simple field | `{{field:name}}` |
| Multiline input | `{{input:notes\|multiline}}` |
| Choice | `{{input:tone\|choice\|Formal\|Friendly}}` |
| Conditional text | `{{if:tone=Formal}}Hello{{else}}Hi{{end}}` |
| Date seven days ahead | `{{date:yyyy-MM-dd\|7}}` |

Fill-in values remain literal text and required empty fields prevent copying. See [macro syntax and Zendesk placeholders](Documentation/MACROS.md) for the complete contract.

![Custom Macros with named reusable blocks, template source, and a resolved sign-off preview](Documentation/Screenshots/custom-macros.png)

## Prepare replies for Zendesk

Insert Zendesk message substitutions such as `{{ticket.requester.first_name}}` through the placeholder picker, including custom ticket and user fields. Quill preserves these tokens for Zendesk to resolve when the reply is used there. No Zendesk account connection is required.

Choose Plain Text or Markdown for each snippet and macro. Markdown receives a native formatted preview; formatted copying supplies HTML, RTF, and plain-text clipboard representations. Copy As Markdown and Copy As Plain Text provide explicit alternatives. Quill edits template source rather than providing a WYSIWYG composer. Unsupported Markdown constructs show preview limitations, and actual Zendesk editor/channel paste acceptance remains to be verified.

## Bring your TextExpander library

**Library → Import from TextExpander…** opens a dedicated review for CSV exports and older `.textexpander` group files. Quill converts supported date, cursor, nested-snippet, and fill-in macros into its own syntax.

Review source and conversion warnings, select the snippets to import, and choose whether to skip or replace abbreviation conflicts. Unsupported content stays excluded. Imports add groups, create a complete safety backup, and support Undo Last Library Change. See the [format research and compatibility matrix](Documentation/TEXTEXPANDER_IMPORT.md) for supported exports and limitations.

## Keep local history without managing Git

Each meaningful save creates an immutable item revision in a transactional SQLite library. History beside Save compares metadata and source, keeps selected versions, and restores a previous version as a new revision. Deleted templates remain recoverable. Settings offers retention of 30, 100, or 500 versions, with kept versions protected separately.

The default library lives at `~/Library/Application Support/Quill/library.sqlite`; Settings can move the complete library to a chosen folder. Portable `.quillbackup` files include definitions, history, retention, and draft checkpoints. Restore presents a review before applying changes. JSON import/export provides saved-definition interchange through one current schema. Corrupt data is surfaced and preserved.

See [content, storage, and history](Documentation/CONTENT_AND_HISTORY.md) for recovery and backup behavior.

## Native controls everywhere

Quill uses SwiftUI split views, system toolbars, menus, SF Symbols, native panels, and a narrow AppKit text editor. Settings manages storage, history, appearance, menu/Dock behavior, launch at login, and expansion policy within the existing workspace.

Expansion defaults to **Until Quill Quits** and requires explicit permission setup and Enable. Choose **15 Minutes**, **1 Hour**, or **Every Time Quill Opens** to control its duration. Every Time Quill Opens resumes only after you explicitly enable it; Pause disarms automatic resumption. Closing the library can leave Quill running in the menu bar, and its Dock icon can be hidden while menu bar access remains available. Quit Quill always ends the running session.

Choose **Settings → Expansion → Insert using → Native Paste (Recommended)** for broader editor compatibility. This explicitly permits temporary clipboard use; existing installations retain Direct Accessibility until you choose. Check **Expand in** to select All Applications or the particular apps you use.

Abbreviations can expand immediately or after Space, Tab or Return. Templates with fill-ins open a compact native panel beside the insertion point, with keyboard focus ready for input. Return expands a completed single-line form; Command-Return submits multiline input; Escape cancels. Choose All Applications or Selected Applications, then manage selections and exclusions through the native app chooser and +/− controls. Native Paste supports editors without writable Accessibility text setters; Direct Accessibility remains available without clipboard use. Both require a safe editable target, and secure input and password fields remain protected. Permission-enabled external target acceptance is tracked in [expansion acceptance](Documentation/EXPANSION_ACCEPTANCE.md).

![Embedded expansion settings with explicit enablement, session duration, permission status, and abbreviation matching controls](Documentation/Screenshots/expansion-settings.png)

## Architecture

Quill targets macOS 26 with Swift 6 complete strict concurrency.

| Layer | Technology |
| --- | --- |
| Workspace and state | SwiftUI, Observation, shared library store |
| Source editing and completion | AppKit `NSTextView`, shared typed completion catalog |
| Template resolution | Pure bounded parser and renderer with literal inputs |
| Markdown | Foundation semantics and native attributed text |
| Persistence | Actor-owned SQLite transactions, immutable revisions, draft checkpoints |
| Expansion | Consent-gated event monitoring and verified Accessibility replacement |
| Updates | Sparkle 2.10.0; signed Quill feed and app-specific key |

The active library has one current storage schema, with no legacy migration or runtime storage fallback. Read the [architecture](Documentation/ARCHITECTURE.md) for ownership, rendering boundaries, and persistence decisions.

## Build and verify

Requires macOS 26 or later, Xcode 26 or later with the macOS 26 SDK, and Swift 6. Open `Quill.xcodeproj`, choose the shared **Quill** scheme, and run on **My Mac**, or use the standardized `Makefile` targets:

```sh
make build   # Debug build for host arch
make test    # Unit tests (no signing required)
make run     # Build and open the Debug .app from DerivedData
make verify  # Tests + git diff --check + unsigned universal Release build
```

To build and install a Developer ID–signed Debug app to `/Applications/Quill.app` (keeping macOS Accessibility and Input Monitoring TCC grants stable across rebuilds), quit Quill normally so draft recovery can flush and run:

```sh
./script/build_and_run.sh
```

The committed Xcode project runs without a generator; `project.yml` is its XcodeGen source specification (regenerated automatically when `xcodegen` is installed). Build artifacts live in external DerivedData. The CI test host is unsigned and must not be used to grant or verify permissions.

GitHub Actions runs CI and tag-driven signed releases through [`dbuskariol/macos-release-kit`](https://github.com/dbuskariol/macos-release-kit). See [verification evidence](Documentation/VERIFICATION.md) and the [native UI audit](Documentation/UI_UX_AUDIT.md) for observations and remaining acceptance.

Repository maintainers use `./script/setup-repository.sh` to configure the required local author/committer identity and hooks. `./script/gh-quill.sh` pins GitHub operations to `dbuskariol` without changing the globally active account.

## Privacy

Templates, history, draft checkpoints, and fill-in values stay on the Mac. Quill does not upload content, log keystrokes, read the clipboard silently, or connect to Zendesk. Choosing Native Paste explicitly permits a temporary local clipboard snapshot for expansion; Quill restores it only if nothing newer has been copied. A bounded typing suffix stays in memory and clears when context changes. Optional aggregate usage statistics are local and opt-in. Markdown preview does not fetch remote images. The last copied payload stays in process memory until cleared or the app quits.

## Status and release

Quill is in active development. The library, embedded Settings, TextExpander import, reusable macros, Zendesk placeholders, native completion, Markdown copying, history, backups, and draft recovery are implemented. Full WYSIWYG editing, rich automatic expansion, cloud sync, and team libraries remain future work.

Version [0.1.6](https://github.com/dbuskariol/Quill/releases/tag/v0.1.6) is published as a signed and notarized universal app. Native Paste adds broader editor support without writable Accessibility text setters, with explicit clipboard consent and ownership-aware restoration. The workspace includes content-sized editors/previews, compact reviews, consistent macro authoring, new-item focus and window-attached file panels. First-launch setup configures permissions and restart persistence; native Quick Actions searches and filters snippets, macros and actions. The compact expansion fill-in panel keeps the library closed, with shared keyboard-focus handling and standard macOS controls. User-confirmed notes insertion and native focus tests are recorded separately from broader editor acceptance. Broader editor coverage, Zendesk paste behavior, and full accessibility acceptance remain tracked. Automatic update checks are off by default; manual checks use the signed Quill feed. See [release preparation](Documentation/RELEASE.md), the [feature matrix](Documentation/FEATURE_MATRIX.md), and the [collaboration roadmap](Documentation/COLLABORATION_ROADMAP.md).
