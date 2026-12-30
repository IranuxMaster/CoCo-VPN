# Releases

`.github/workflows/release.yml` builds the Windows installer and the arm64 Android APK from a tag and puts them into a
**draft** pre-release. It cannot be started by pushing a tag, it never publishes, and it never changes an existing
release. Publishing is the owner's own step, by hand, on GitHub.

## Version

- `AMNEZIAVPN_VERSION` in `CMakeLists.txt`: always four numbers, because the Windows version resources need them.
  The first published version is `0.1.0.1` (`0.1.0.0` was not published); the next beta is `0.1.0.2`. The tag is `v` and
  the version: `v0.1.0.1`.
- `APP_ANDROID_VERSION_CODE` in the same file: +1 on every release. It continues Amnezia's count (2171), so it always
  rises although the visible version started again.

## Changing the workflow or its script

A pull request that changes `release.yml` or `deploy/release/` runs only the first job. When the change touches a later
step (building, signing, notes, checksums), start one rehearsal on the branch once the change is ready, and name it in
the pull request: `gh workflow run release.yml --ref <branch>`.

## Making a draft

1. In one pull request: the version, the version code, `docs/releases/v<version>.md` (Persian and English,
   without its `<!-- unfinished -->` line; the file name and the source tag in it name the new version) and the version in a `CHANGELOG.md` heading.
2. While that commit is the head of `main`, start `from-source.yml` and `android-emulator.yml` there by hand. Both must pass
   on exactly that commit; runs of a pull request do not count. Start `windows-build.yml` by hand too: a push that touches
   only the version and documents skips its jobs with a Linux guest.
3. Only when both are green, tag that commit, then rehearse and start:

   ```bash
   gh workflow run release.yml --ref v0.1.0.2                      # rehearsal: everything, but no release
   gh workflow run release.yml --ref v0.1.0.2 -f dry_run=false     # creates the draft
   ```

   `-f platforms=windows` leaves Android out, and the notes then say so.
4. Someone who did not write the changes installs the files of the draft and walks through them as a user would.
5. The owner publishes the draft.
6. Right after that, one documents pull request: the ports table in `docs/UPSTREAM.md`, and the rows of
   `docs/ai/KNOWN_ISSUES.md` that end with this release.

If a run fails after it created a draft, delete that draft by hand and start again.

## What it refuses

A real run stops before building when: it was not started on the tag that matches the version; the commit is not on
`main`; the version or the version code did not rise; the notes are missing or unfinished; a run from step 2 is missing
or failed; the newest Linux, Windows or Android run on the commit is not green; a release for the tag exists; or the
Android key is not set up. The same list is only a warning in a rehearsal. Tests: `deploy/release/test_release.py`.

Then the ordinary Linux, Windows and Android workflows run on the tag. The release needs all of them.

## Android release key

Three repository secrets, which only the owner creates. No workflow creates or changes a secret:

| Secret | Holds |
|---|---|
| `ANDROID_RELEASE_KEYSTORE_BASE64` | the keystore file, base64 |
| `ANDROID_RELEASE_KEYSTORE_KEY_ALIAS` | the alias of the key |
| `ANDROID_RELEASE_KEYSTORE_KEY_PASS` | the password of the keystore and of the key (the same) |

Only the job that creates the draft gets them. The build itself signs with a throwaway key, as on every pull request; that
job replaces the signature, checks the app id and version, and refuses a throwaway certificate. Android accepts an update
only with the same key, so a lost key means every user has to uninstall first.

## Files

A draft holds the installer, the APK and `SHA256SUMS.txt`; the notes also give the commit, the build log and the
certificate's fingerprint. The files built in the run are deleted from it at the end. The installer has no code signature, so
Windows warns about it.
