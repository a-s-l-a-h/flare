// Command flare: create, extend, run and upgrade Flare projects.
package main

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"time"

	"github.com/spf13/cobra"
)

// Overwritten at release time by GoReleaser (-ldflags -X main.cliVersion=...).
var cliVersion = "0.5.0-dev"

func main() {
	root := &cobra.Command{
		Use:           "flare",
		Short:         "Flare CLI - Server-Driven UI for Phoenix + DivKit",
		SilenceUsage:  true,
		SilenceErrors: true,
	}
	root.AddCommand(versionCmd(), doctorCmd(), releasesCmd(), createCmd(), addCmd(), upgradeCmd(), clientCmd(), runCmd())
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
			var needWeb, needAndroid, needIOS bool
			if _, m, err := loadManifest(); err == nil {
				needWeb, needAndroid, needIOS = m.has("web"), m.has("android"), m.has("ios")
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
			tool("java (android)", needAndroid, "java", "-version")
			home := os.Getenv("ANDROID_HOME")
			if home == "" {
				home = os.Getenv("ANDROID_SDK_ROOT")
			}
			report("ANDROID_HOME (android)", needAndroid, home != "" && dirExists(home), home)
			tool("adb (android)", needAndroid, "adb", "--version")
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