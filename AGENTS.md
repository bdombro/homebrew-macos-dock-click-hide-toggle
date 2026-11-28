# Agent notes

- Do not reinstall or replace the installed app unless explicitly requested. Keep changes in the checkout until the requested review and implementation work is complete.
- When explicitly asked to install or reinstall the app, start its Homebrew service after installation succeeds.
- Build and sign through `scripts/build.ts` using the `just` recipe; do not replace, install, or sign binaries manually.
- Use `scripts/release.ts` through `just release` for version bumps and releases; do not manually edit synchronized release metadata.

## Service failure diagnosis

On 2026-11-28, after a macOS and Homebrew upgrade, the executable was installed but its LaunchAgent was absent from launchd.

- Accessibility permission was accepted immediately after restart.
- No crash report was present.
- The retained log showed event-tap disable/re-enable events but no fatal exit.
- Restarting the Homebrew service restored operation.
- The original unload was not recoverable from retained logs, so its cause remains unproven.
- First distinguish an unloaded LaunchAgent from a running process with a failed event tap. App logs cannot diagnose a service that never launched.
