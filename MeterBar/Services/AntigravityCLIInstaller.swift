//
//  AntigravityCLIInstaller.swift
//  MeterBar
//
//  Installs the Antigravity CLI (`agy`) on request. MeterBar downloads and runs
//  nothing itself: it stages a script, Terminal runs it, and nothing happens
//  until the user presses Return there.
//

import Foundation

struct AntigravityCLIInstallerError: LocalizedError {
    let reason: String

    var errorDescription: String? {
        "Could not open Terminal to install agy: \(reason)"
    }
}

enum AntigravityCLIInstaller {
    /// Google's documented installer. A constant: nothing user-supplied ever
    /// reaches the command line.
    static let installerURL = "https://antigravity.google/cli/install.sh"
    static let installCommand = "curl -fsSL \(installerURL) | bash"

    /// The Terminal script behind the Install button. `agy` owns its own
    /// sign-in, so the script only offers to start it.
    static func installScript(realHomeDirectory: String = ServiceSupport.realHomeDirectory()) -> String {
        """
        #!/bin/zsh
        set -u
        set -o pipefail
        export HOME=\(ClaudeCodeReconnectService.shellQuoted(realHomeDirectory))
        INSTALLED_AGY="$HOME/.local/bin/agy"

        finish() {
          read -r "?Press Return to close this window."
          exit $1
        }

        echo "MeterBar: install the Antigravity CLI (agy)"
        echo
        echo "This runs Google's installer:"
        echo "  \(installCommand)"
        echo "Source: \(installerURL)"
        echo
        echo "It installs agy to ~/.local/bin/agy without sudo."
        echo "Google's installer then runs 'agy install', which adds ~/.local/bin to PATH in your shell profile"
        echo "and may update old agy aliases."
        echo
        echo "Press Return to continue, or Ctrl-C to cancel."
        if ! read -r; then
          echo "No confirmation received. Nothing was installed."
          exit 1
        fi

        curl -fsSL '\(installerURL)' | bash
        install_status=$?
        echo
        if (( install_status != 0 )); then
          echo "Install failed with exit code $install_status."
          finish $install_status
        fi
        if [[ ! -x "$INSTALLED_AGY" ]]; then
          echo "The installer finished, but $INSTALLED_AGY was not found."
          finish 1
        fi
        if ! "$INSTALLED_AGY" --version; then
          echo "agy was installed, but 'agy --version' failed."
          finish 1
        fi

        echo
        echo "agy is installed."
        echo "Start agy now to sign in? [Y/n]"
        if read -r answer; then
          case "$answer" in
            [Nn]*) echo "You can sign in later by running: $INSTALLED_AGY" ;;
            *) "$INSTALLED_AGY" ;;
          esac
        fi
        echo
        echo "Return to MeterBar and press Refresh now."
        finish 0
        """
    }

    /// Stages the script beside the other Terminal scripts, owner-only, and
    /// subject to the same retention sweep.
    static func writeInstallScript(
        in directory: URL = ClaudeCodeReconnectService.scriptsDirectory(),
        realHomeDirectory: String = ServiceSupport.realHomeDirectory()
    ) throws -> URL {
        try SecureFileWriter.ensurePrivateDirectory(directory)
        ClaudeCodeReconnectService.purgeReconnectScripts(in: directory)

        let scriptURL = directory.appendingPathComponent("install-agy-\(UUID().uuidString).command")
        try SecureFileWriter.write(
            installScript(realHomeDirectory: realHomeDirectory),
            to: scriptURL,
            permissions: SecureFileWriter.privateExecutable
        )
        return scriptURL
    }

    static func openInstallTerminal(
        in directory: URL = ClaudeCodeReconnectService.scriptsDirectory(),
        open: (URL) throws -> Void = ClaudeCodeReconnectService.openInTerminal
    ) throws {
        let scriptURL = try writeInstallScript(in: directory)
        do {
            try open(scriptURL)
        } catch let ClaudeCodeReconnectError.launchFailed(reason) {
            // The shared opener words its error for a sign-in.
            throw AntigravityCLIInstallerError(reason: reason)
        }
    }
}
