---
name: artifacts
description: use when the user gives you a claude artifact link or mentions the word "artifact"
---

# Publish artifact

Use the `artifact` CLI.

```bash
# A directory: every file is uploaded, hidden files are skipped, relative
# paths are kept, and the URL serves its index.html.
artifact publish ./report

# A single file: on s3 the URL points at the file itself; on claude it must
# be an HTML page.
artifact publish ./summary.html

# Publish a new version of an artifact and keep its URL: pass its ID or URL.
artifact publish -id https://.../report-1a2b3c4d/ ./report

# Artifacts from every machine (on claude: yours and ones shared with you).
artifact list
artifact list -json

# Download the original files, keeping directories. DEST must be new or empty.
# s3 only: -version N pulls an older version.
artifact pull [-version N] <id-or-url> ./dest

# Comment threads (open ones; -all adds resolved ones), with author, text,
# time, thread ID and what each is attached to.
artifact comments list <id-or-url> [-all] [-json]

# s3 only: reply to a thread, or resolve it with an optional last comment.
artifact comments reply <id-or-url> <thread> -m "Fixed in v3"
artifact comments resolve <id-or-url> <thread> [-m "Done"]

# Print new versions, comments (and whether they were sent to the agent)
# and resolved threads as they happen. -count N exits after N events;
# -no-comments watches versions only; -json prints one object per line.
artifact watch <id-or-url> [-interval 30] [-count N] [-no-comments] [-json]
```

`artifact publish` prints the URL on stdout; give it to the user as is.
Diagnostics go to stderr.

- Make pages self-contained: inline CSS and JS or keep assets in the same
  directory, and link them with relative paths.
- Anyone with the URL can open an S3 artifact. For Claude artifacts, use the
  artifact's Share menu to manage who can open it. Don't publish secrets,
  credentials or private data the user hasn't asked to share.
- There is no delete command. Republish with `-id` to replace files.
- `-id` only takes an ID or URL you were given, never one you make up;
  publish without it to start a new artifact.
- `watch` only reports. It never pulls, republishes, replies or starts
  anything; act on events only as the user asks.
- Reply to or resolve a thread only when it was sent to the agent
  (`sent_to_claude`) or the user asks you to.

## Design

Every HTML artifact is always dark themed in Vercel's style (Geist):
minimalist, function first.

- Dark only: near-black background (`#0a0a0a`), slightly lighter surfaces
  (`#111`), 1px borders (`#262626`), primary text `#ededed`, muted text
  `#a1a1a1`. Set `color-scheme: dark`. No light mode toggle.
- Color is for meaning, not decoration: a single accent (`#52a8ff` blue)
  for links and focus, plus red, amber and green for status. No gradients,
  glows, glassmorphism or decorative illustrations.
- Type: `Geist, system-ui` and `"Geist Mono", ui-monospace`. Don't load
  fonts from a CDN; bundle them in the artifact or rely on the fallback.
  Small size scale, tight headings, mono for code, numbers and IDs,
  `font-variant-numeric: tabular-nums` in tables.
- Layout: content first, a narrow max-width column or a dense grid, generous
  whitespace, 6-8px radius, borders instead of shadows. No hero sections,
  marketing copy or filler; the first screen shows the content.
- Motion only where it helps (hover, focus, disclosure), short and subtle.
  Keep contrast accessible and visible focus rings.

## s3

- The CLI holds no credentials. Never look for or ask for an upload token.
- Every publish is a new version; the URL shows the latest, with a toolbar
  to switch versions and comment. Threads record the version they were
  started on (`version`) and what they point at (`anchor`: a `quote` of
  selected text, or an element `selector` with a `pin` position in it).
- The site's front page is a searchable gallery of every artifact. An
  artifact's title there is its page's `<title>`, a Markdown file's first
  `# heading`, or else its file or directory name, so give pages a real
  `<title>`.
- Each version's files are deleted about six months after it was published;
  republishing with `-id` keeps an artifact longer. Don't use artifacts as
  permanent storage.

## claude

- `comments reply`, `comments resolve` and `pull -version` fail with "not
  supported"; reply in the artifact's page instead.
- A directory needs a top-level `index.html`. Claude serves only common web
  file types (HTML, CSS, JS, JSON, text, images, fonts, audio, video, PDF,
  WASM), at most 255 files and 15 MB per publish; the CLI names the file
  that breaks a limit.
- `Could not upload. Please log in to Claude using: artifact -claude-login`
  means the user must log in. Tell them to run `artifact -claude-login`
  themselves; it opens a browser. Never run it for them, and never read or
  ask for its credentials.
