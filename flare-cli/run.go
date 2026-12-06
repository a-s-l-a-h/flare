package main

import (
	"context"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"

	"github.com/spf13/cobra"
)

func runCmd() *cobra.Command {
	return &cobra.Command{
		Use:       "run <server|web|android|ios>",
		Short:     "Start Phoenix (+ build the web client). Android / iOS: prints how to run them",
		Args:      cobra.ExactArgs(1),
		ValidArgs: []string{"server", "web", "android", "ios"},
		RunE: func(cmd *cobra.Command, args []string) error {
			target := strings.ToLower(args[0])
			root, m, err := loadManifest()
			if err != nil {
				return err
			}
			server := m.serverDir(root)

			if target != "server" {
				if err := validTarget(target); err != nil {
					return err
				}
				if !m.has(target) || !dirExists(m.clientDir(root, target)) {
					return fmt.Errorf("the %s client is not added - run `flare add %s` first", target, target)
				}
			}

			switch target {
			case "android":
				printAndroidRunGuide(root, m)
				return nil
			case "ios":
				printIOSRunGuide(root, m)
				return nil
			}

			ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
			defer stop()

			serverDone := make(chan error, 1)
			go func() {
				fmt.Println("[server] starting Phoenix (mix phx.server) ...")
				serverDone <- runCtx(ctx, server, "mix", "phx.server")
			}()

			if target == "web" {
				if stepErr := runWeb(ctx, root, m); stepErr != nil && ctx.Err() == nil {
					stop()
					<-serverDone
					return stepErr
				}
			}

			err = <-serverDone // keep serving until Phoenix exits or Ctrl+C
			if ctx.Err() != nil {
				fmt.Println("\nStopped.")
				return nil
			}
			if err != nil {
				return fmt.Errorf("phoenix server exited: %w", err)
			}
			return nil
		},
	}
}

func runWeb(ctx context.Context, root string, m *Manifest) error {
	dir := m.clientDir(root, "web")
	if !dirExists(filepath.Join(dir, "node_modules")) {
		fmt.Println("[web] node_modules missing - npm install ...")
		if err := runCtx(ctx, dir, "npm", "install"); err != nil {
			return err
		}
	}
	fmt.Println("[web] building (npm run build) ...")
	if err := runCtx(ctx, dir, "npm", "run", "build"); err != nil {
		return fmt.Errorf("web build failed: %w", err)
	}
	fmt.Println("[web] ready -> http://localhost:4000")
	return nil
}

func printAndroidRunGuide(root string, m *Manifest) {
	fmt.Printf(`The Flare CLI does not launch Android apps directly (every machine's Android setup is different).
Open the client folder in Android Studio and run it there:

  1. Start the Phoenix server (in its own terminal):
       cd "%s"
       mix phx.server

  2. Open this folder in Android Studio, wait for Gradle sync, then press Run:
       %s

  3. In the app, enter the server URL:
       http://10.0.2.2:4000/             (Android emulator)
       http://<your-computer-ip>:4000/   (real phone on the same Wi-Fi)
`, m.serverDir(root), m.clientDir(root, "android"))
}

func printIOSRunGuide(root string, m *Manifest) {
	fmt.Printf(`The Flare CLI does not launch iOS apps directly (needs macOS + Xcode).
Run it manually:

  1. Start the Phoenix server (in its own terminal):
       cd "%s"
       mix phx.server

  2. Generate and open the Xcode project:
       cd "%s"
       xcodegen generate
       open FlareApp.xcodeproj
     Pick a simulator or device in Xcode and press Run.

  3. In the app, enter the server URL:
       http://localhost:4000/            (iOS Simulator)
       http://<your-computer-ip>:4000/   (real device on the same Wi-Fi)
`, m.serverDir(root), m.clientDir(root, "ios"))
}