// Command flare: create Flare workspaces, add clients, check tools, run server / web client.
package main

import (
	"bufio"
	"bytes"
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"github.com/spf13/cobra"
)

// Overwritten at release time by GoReleaser (-ldflags -X main.cliVersion=...).
var cliVersion = "0.0.135-dev"

// --workspace <path>: lets the portable binary work on a workspace from any folder.
var workspaceFlag string

// One shared reader: creating a new bufio.Reader per prompt can lose buffered input.
var stdin = bufio.NewReader(os.Stdin)

func main() {
	root := &cobra.Command{
		Use:           "flare",
		Short:         "Flare CLI - Server-Driven UI for Phoenix + DivKit",
		SilenceUsage:  true,
		SilenceErrors: true,
	}
	root.PersistentFlags().StringVar(&workspaceFlag, "workspace", "",
		"path of an existing Flare workspace (default: search upward from the current folder)")
	root.AddCommand(versionCmd(), doctorCmd(), releasesCmd(), createCmd(), addCmd(), runCmd())
	if err := root.Execute(); err != nil {
		fmt.Fprintln(os.Stderr, "Error:", err)
		os.Exit(1)
	}
}

// ---------------------------------------------------------------- helpers --

func step(f string, a ...any) { fmt.Printf("  -> "+f+"\n", a...) }
func warn(f string, a ...any) { fmt.Printf("  [WARN] "+f+"\n", a...) }

func fileExists(p string) bool {
	i, err := os.Stat(p)
	return err == nil && !i.IsDir()
}

func dirExists(p string) bool {
	i, err := os.Stat(p)
	return err == nil && i.IsDir()
}

func hasCmd(name string) bool {
	_, err := exec.LookPath(name)
	return err == nil
}

// isInteractive is true when stdin is a real terminal (so prompts make sense).
func isInteractive() bool {
	st, err := os.Stdin.Stat()
	return err == nil && st.Mode()&os.ModeCharDevice != 0
}

// ask prints a prompt and returns the typed line (or def when Enter / EOF).
func ask(prompt, def string) string {
	if def != "" {
		fmt.Printf("%s [%s]: ", prompt, def)
	} else {
		fmt.Printf("%s: ", prompt)
	}
	line, _ := stdin.ReadString('\n')
	line = strings.TrimSpace(line)
	if line == "" {
		return def
	}
	return line
}

// expandPath turns "~/x", relative or quoted paths into an absolute path.
func expandPath(p string) (string, error) {
	p = strings.TrimSpace(strings.Trim(strings.TrimSpace(p), `"'`))
	if p == "~" || strings.HasPrefix(p, "~/") || strings.HasPrefix(p, `~\`) {
		home, err := os.UserHomeDir()
		if err != nil {
			return "", err
		}
		p = filepath.Join(home, p[1:])
	}
	return filepath.Abs(p)
}

// run executes a command, streaming output and passing stdin through.
func run(dir, name string, args ...string) error {
	c := exec.Command(name, args...)
	c.Dir = dir
	c.Stdout, c.Stderr, c.Stdin = os.Stdout, os.Stderr, os.Stdin
	if err := c.Run(); err != nil {
		return fmt.Errorf("%s %s: %w", name, strings.Join(args, " "), err)
	}
	return nil
}

// runCtx is for long-running processes; it is killed when ctx is cancelled.
func runCtx(ctx context.Context, dir, name string, args ...string) error {
	c := exec.CommandContext(ctx, name, args...)
	c.Dir = dir
	c.Stdout, c.Stderr = os.Stdout, os.Stderr
	c.WaitDelay = 5 * time.Second
	if err := c.Run(); err != nil {
		return fmt.Errorf("%s %s: %w", name, strings.Join(args, " "), err)
	}
	return nil
}

// output returns trimmed stdout+stderr (errors ignored).
func output(dir, name string, args ...string) string {
	c := exec.Command(name, args...)
	c.Dir = dir
	var b bytes.Buffer
	c.Stdout, c.Stderr = &b, &b
	_ = c.Run()
	return strings.TrimSpace(b.String())
}

// ----------------------------------------------------------------- version --

func versionCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "version",
		Short: "Print the Flare CLI version",
		Run:   func(cmd *cobra.Command, args []string) { fmt.Printf("flare %s\n", cliVersion) },
	}
}

// ------------------------------------------------------------------ doctor --

func doctorCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "doctor",
		Short: "Check that the tools Flare needs are installed",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, args []string) error {
			var needWeb, needIOS bool
			if _, m, err := loadManifest(); err == nil {
				needWeb, needIOS = m.has("web"), m.has("ios")
				fmt.Printf("Project: %s (Flare %s)\n\n", m.AppName, m.FlareVersion)
			}

			failed := false
			report := func(name string, required, ok bool, detail string) {
				mark := "[ OK ]"
				if !ok {
					if required {
						mark, failed = "[FAIL]", true
					} else {
						mark = "[WARN]"
					}
				}
				fmt.Printf("  %s %-26s %s\n", mark, name, detail)
			}
			tool := func(label string, required bool, bin, arg string) {
				if !hasCmd(bin) {
					report(label, required, false, "not found in PATH")
					return
				}
				first := strings.SplitN(output("", bin, arg), "\n", 2)[0]
				report(label, required, true, first)
			}

			// git must be >= 2.25 for Mix's sparse checkout.
			if !hasCmd("git") {
				report("git (>= 2.25)", true, false, "not found in PATH")
			} else {
				v := output("", "git", "--version")
				var maj, mn int
				fmt.Sscanf(strings.TrimPrefix(v, "git version "), "%d.%d", &maj, &mn)
				ok := maj > 2 || (maj == 2 && mn >= 25)
				if !ok {
					v += " (too old, need >= 2.25)"
				}
				report("git (>= 2.25)", true, ok, v)
			}
			tool("elixir", true, "elixir", "--version")
			tool("mix", true, "mix", "--version")
			tool("node (web)", needWeb, "node", "--version")
			tool("npm (web)", needWeb, "npm", "--version")

			// Android is built from Android Studio (its own JDK/SDK), so these are hints only.
			tool("java (android, optional)", false, "java", "-version")
			home := os.Getenv("ANDROID_HOME")
			if home == "" {
				home = os.Getenv("ANDROID_SDK_ROOT")
			}
			report("ANDROID_HOME (optional)", false, home != "" && dirExists(home), home)
			tool("adb (android, optional)", false, "adb", "--version")

			if runtime.GOOS == "darwin" {
				tool("xcodebuild (ios)", needIOS, "xcodebuild", "-version")
				tool("xcodegen (ios)", needIOS, "xcodegen", "--version")
			}

			fmt.Println()
			if failed {
				return fmt.Errorf("one or more required tools are missing")
			}
			fmt.Println("Everything required is installed.")
			return nil
		},
	}
}