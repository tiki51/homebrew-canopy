require "open3"
require "socket"

class Canopy < Formula
  desc "Local-first workspace where AI coding agents work as a team"
  homepage "https://github.com/tiki51/canopy"
  url "https://github.com/tiki51/canopy/releases/download/v0.1.0-beta.14/canopy-0.1.0-beta.14-aarch64-apple-darwin.tar.gz"
  sha256 "42190d0b52b2e351f800f90558941bd11718be71af6e19eb26c9347095fe8d98"
  license "MIT"

  depends_on arch: :arm64
  depends_on :macos
  # Erlang's crypto NIF links Homebrew's libcrypto.
  depends_on "openssl@3"

  def install
    libexec.install Dir["*"]

    (bin/"canopy").write <<~SH
      #!/bin/sh
      set -eu

      if [ -n "${CANOPY_STATE_DIR:-}" ]; then
        state_dir="$CANOPY_STATE_DIR"
      elif [ -n "${XDG_DATA_HOME:-}" ]; then
        state_dir="$XDG_DATA_HOME/canopy"
      else
        state_dir="$HOME/Library/Application Support/Canopy"
      fi

      config_dir="$state_dir/config"
      secret_file="${CANOPY_SECRET_FILE:-$config_dir/secret_key_base}"
      umask 077
      mkdir -p "$config_dir" "${CANOPY_FILES_DIR:-$state_dir/files}"

      if [ -z "${SECRET_KEY_BASE:-}" ]; then
        if [ ! -s "$secret_file" ]; then
          secret=$(/usr/bin/openssl rand -hex 64)
          (set -C; printf '%s\n' "$secret" > "$secret_file") 2>/dev/null || true
        fi
        IFS= read -r SECRET_KEY_BASE < "$secret_file"
      fi

      PORT="${PORT:-4000}"
      DATABASE_PATH="${DATABASE_PATH:-$state_dir/canopy.db}"
      CANOPY_FILES_DIR="${CANOPY_FILES_DIR:-$state_dir/files}"
      CANOPY_URL="${CANOPY_URL:-http://127.0.0.1:$PORT}"

      export PORT DATABASE_PATH CANOPY_FILES_DIR CANOPY_URL SECRET_KEY_BASE

      seed() {
        (
          unset PHX_SERVER
          exec "#{libexec}/bin/canopy" eval 'Code.ensure_loaded!(Canopy.Release); if function_exported?(Canopy.Release, :seed, 0), do: Canopy.Release.seed(), else: (Application.ensure_all_started(:canopy); Code.eval_file(Application.app_dir(:canopy, "priv/repo/seeds.exs")))'
        )
      }

      if [ "${1:-}" = "seed" ]; then
        shift
        if [ "$#" -ne 0 ]; then
          printf '%s\n' "usage: canopy seed" >&2
          exit 64
        fi
        seed
        exit
      fi

      # launchd starts services with a minimal PATH, so engines (claude, opencode, codex)
      # and the tools agents run (git, mix, npm) would not resolve. Adopt the
      # PATH from the user's interactive login shell (zsh, bash, or fish), or
      # CANOPY_PATH when it is set. The probe is capped at 10 seconds so a shell
      # startup file that blocks cannot stall the service.
      if [ "${1:-}" = "start" ]; then
        if [ -n "${CANOPY_PATH:-}" ]; then
          PATH="$CANOPY_PATH:$PATH"
        else
          user_shell="${SHELL:-}"
          if [ -z "$user_shell" ]; then
            user_shell=$(/usr/bin/dscl . -read "/Users/$(/usr/bin/id -un)" UserShell 2>/dev/null | /usr/bin/awk '{ print $2 }') || true
          fi
          if [ -x "${user_shell:-}" ]; then
            shell_path=$(/usr/bin/perl -e '$t = shift; $pid = fork; exit 1 unless defined $pid; if (!$pid) { setpgrp(0, 0); exec @ARGV; exit 127 } $SIG{ALRM} = sub { kill "KILL", -$pid; exit 1 }; alarm $t; waitpid($pid, 0); exit($? >> 8)' 10 \\
              "$user_shell" -ilc '/bin/echo; /bin/echo __CANOPY_PATH__; /usr/bin/printenv PATH' </dev/null 2>/dev/null |
              /usr/bin/awk 'found { print; exit } $0 == "__CANOPY_PATH__" { found = 1 }') || true
            if [ -n "${shell_path:-}" ]; then
              PATH="$shell_path:$PATH"
            fi
          fi
        fi
        export PATH
      fi

      if [ "${1:-}" = "start" ] && [ ! -e "$DATABASE_PATH" ]; then
        seed
      fi

      PHX_SERVER=true
      export PHX_SERVER
      exec "#{libexec}/bin/canopy" "$@"
    SH
  end

  def caveats
    epmd = Dir[opt_libexec/"erts-*/bin/epmd"].first || "epmd"

    <<~EOS
      Canopy is currently an Apple Silicon beta.

      Start Canopy now and automatically at login with:
        brew services start tiki51/canopy/canopy

      Stop the background service with:
        brew services stop tiki51/canopy/canopy

      To run Canopy in the foreground instead:
        canopy start

      A new database receives the default agents automatically. To add any
      missing defaults later without overwriting customized agents, run:
        canopy seed

      Then open http://127.0.0.1:4000. User data is stored under:
        ~/Library/Application Support/Canopy

      Claude Code, OpenCode and Codex are optional, independently installed engines.

      Releases before 0.1.0-beta.14 started an Erlang port mapper (epmd) that
      listens on port 4369 on every network interface and outlives upgrades.
      After restarting the service, stop it (it refuses while nodes are
      registered) or reboot:
        #{epmd} -kill
    EOS
  end

  service do
    run [opt_bin/"canopy", "start"]
    keep_alive true
    environment_variables PATH: std_service_path_env
    log_path var/"log/canopy.log"
    error_log_path var/"log/canopy.log"
  end

  test do
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    server.close

    ENV["CANOPY_STATE_DIR"] = (testpath/"state").to_s
    ENV["PORT"] = port.to_s
    ENV["CANOPY_URL"] = "http://127.0.0.1:#{port}"

    log = testpath/"canopy.log"
    pid = spawn bin/"canopy", "start", out: log.to_s, err: [:child, :out]

    begin
      response = ""

      60.times do
        response, status = Open3.capture2e(
          "/usr/bin/curl", "--fail", "--silent", "http://127.0.0.1:#{port}/health"
        )
        break if status.success?

        sleep 1
      end

      assert_match '"status":"ok"', response
      assert_path_exists testpath/"state/canopy.db"
      assert_match "created agent @backend", File.binread(log).scrub
      seed_output = shell_output("#{bin}/canopy seed")
      assert_match "agent @backend already exists", seed_output
    ensure
      Process.kill("TERM", pid)
      Process.wait(pid)
    end
  end
end
