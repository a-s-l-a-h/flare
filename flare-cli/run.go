package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"time"

	"github.com/spf13/cobra"
)

func runCmd() *cobra.Command {
	return &cobra.Command{
		Use:       "run <server|web|android|ios>",
		Short:     "Start Phoenix and build/launch a client",
		Args:      cobra.ExactArgs(1),
		ValidArgs: []string{"server", "web", "android", "ios"},
		RunE: func(cmd *cobra.Command, args []string) error {
			target := strings.ToLower(args[0])
			root, m, err := loadManifest()
			if err != nil {
				return err
			}
			server := m.serverDir(root)

			// Validate first, so mistakes fail instantly (before the slow server start).
			if target != "server" {
				if err := validTarget(target); err != nil {
					return err
				}
				if !m.has(target) || !dirExists(clientDir(root, target)) {
					return fmt.Errorf("the %s client is not added - run `flare add %s` first", target, target)
				}
				if target == "ios" && runtime.GOOS != "darwin" {
					return fmt.Errorf("iOS builds need macOS with Xcode")
				}
			}

			ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
			defer stop()

			serverDone := make(chan error, 1)
			go func() {
				fmt.Println("[server] starting Phoenix (mix phx.server) ...")
				serverDone <- runCtx(ctx, server, "mix", "phx.server")
			}()

			var stepErr error
			switch target {
			case "web":
				stepErr = runWeb(ctx, root)
			case "android":
				stepErr = runAndroid(ctx, root, m)
			case "ios":
				stepErr = runIOS(ctx, root, m)
			}

			// A failed client step (not just Ctrl+C): stop Phoenix, wait for it, report.
			if stepErr != nil && ctx.Err() == nil {
				stop()
				<-serverDone
				return stepErr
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

func runWeb(ctx context.Context, root string) error {
	dir := clientDir(root, "web")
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

func runAndroid(ctx context.Context, root string, m *Manifest) error {
	dir := clientDir(root, "android")
	name := "gradlew"
	if runtime.GOOS == "windows" {
		name = "gradlew.bat"
	}
	gradle := filepath.Join(dir, name) // absolute path: Go refuses to run a bare ./gradlew
	if !fileExists(gradle) {
		if !hasCmd("gradle") {
			return fmt.Errorf("no Gradle wrapper in %s and no `gradle` on PATH - open the folder once in Android Studio", dir)
		}
		gradle = "gradle"
	}
	fmt.Println("[android] building + installing the debug app (needs a device or emulator) ...")
	if err := runCtx(ctx, dir, gradle, "installDebug"); err != nil {
		return fmt.Errorf("gradle installDebug failed: %w", err)
	}
	pkg := m.Clients["android"].Package
	if pkg == "" {
		pkg = oldAndroidPkg
	}
	fmt.Printf("[android] launching %s/.MainActivity\n", pkg)
	if err := runCtx(ctx, dir, "adb", "shell", "am", "start", "-n", pkg+"/.MainActivity"); err != nil {
		return fmt.Errorf("adb launch failed: %w", err)
	}
	fmt.Println("[android] in the app enter:  http://10.0.2.2:4000/   (emulator -> your computer)")
	return nil
}

func simulatorBooted() bool {
	return strings.Contains(output("", "xcrun", "simctl", "list", "devices", "booted"), "(Booted)")
}

func runIOS(ctx context.Context, root string, m *Manifest) error {
	dir := clientDir(root, "ios")
	if !hasCmd("xcodegen") {
		return fmt.Errorf("xcodegen not found: brew install xcodegen")
	}
	fmt.Println("[ios] xcodegen generate ...")
	if err := runCtx(ctx, dir, "xcodegen", "generate"); err != nil {
		return err
	}
	fmt.Println("[ios] building for the iOS Simulator ...")
	if err := runCtx(ctx, dir, "xcodebuild",
		"-project", "FlareApp.xcodeproj", "-scheme", "FlareApp",
		"-sdk", "iphonesimulator", "-destination", "generic/platform=iOS Simulator",
		"-derivedDataPath", "build", "build"); err != nil {
		return fmt.Errorf("xcodebuild failed: %w", err)
	}

	if !simulatorBooted() {
		fmt.Println("[ios] no booted simulator - opening Simulator.app ...")
		_ = output("", "open", "-a", "Simulator")
		deadline := time.Now().Add(90 * time.Second)
		for !simulatorBooted() {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			if time.Now().After(deadline) {
				return errors.New("timed out waiting for the iOS Simulator to boot")
			}
			time.Sleep(2 * time.Second)
		}
	}

	app := filepath.Join(dir, "build", "Build", "Products", "Debug-iphonesimulator", "FlareApp.app")
	fmt.Println("[ios] installing ...")
	if err := runCtx(ctx, dir, "xcrun", "simctl", "install", "booted", app); err != nil {
		return err
	}
	prefix := m.Clients["ios"].Bundle
	if prefix == "" {
		prefix = "dev.flareframework"
	}
	bundleID := prefix + ".FlareApp" // XcodeGen default: <bundleIdPrefix>.<targetName>
	fmt.Printf("[ios] launching %s\n", bundleID)
	if err := runCtx(ctx, dir, "xcrun", "simctl", "launch", "booted", bundleID); err != nil {
		return err
	}
	fmt.Println("[ios] in the app enter:  http://localhost:4000/")
	return nil
}