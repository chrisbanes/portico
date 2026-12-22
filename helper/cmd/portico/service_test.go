package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"testing"
	"time"

	"github.com/chrisbanes/portico/helper/internal/installation"
	"github.com/chrisbanes/portico/helper/internal/ipc"
	"github.com/chrisbanes/portico/helper/internal/management"
	"github.com/chrisbanes/portico/helper/internal/portal"
	"github.com/chrisbanes/portico/helper/internal/service"
)

// The built CLI against the built service, on its fake runtime.
func TestAgainstService(t *testing.T) {
	gobin, err := exec.LookPath("go")
	if err != nil {
		t.Skip("no go toolchain")
	}
	bin := t.TempDir()
	for _, args := range [][]string{
		{"build", "-o", filepath.Join(bin, "portico"), "."},
		{"build", "-tags", "porticofake", "-o", filepath.Join(bin, "portico-service"), "../portico-service"},
	} {
		if out, err := exec.Command(gobin, args...).CombinedOutput(); err != nil {
			t.Fatalf("go %v: %v\n%s", args, err, out)
		}
	}
	// Short enough for a socket path.
	dir, err := os.MkdirTemp("/tmp", "cli")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	run, state, fake := filepath.Join(dir, "run"), filepath.Join(dir, "state"), filepath.Join(dir, "fake")
	for _, d := range []string{run, fake} {
		if err := os.Mkdir(d, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	var log bytes.Buffer
	daemon := exec.Command(filepath.Join(bin, "portico-service"), "--variant", "test", "--state-root", state, "--runtime-dir", run, "--fake-runtime", fake)
	daemon.Stderr = &log
	if err := daemon.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		daemon.Process.Signal(syscall.SIGTERM)
		daemon.Wait()
		if t.Failed() {
			t.Log(log.String())
		}
	})
	id := seed(t, run)

	cli := func(args ...string) document {
		t.Helper()
		ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		defer cancel()
		var stderr bytes.Buffer
		cmd := exec.CommandContext(ctx, filepath.Join(bin, "portico"), append(args, "--json", "--variant", "test", "--runtime-dir", run)...)
		cmd.Stderr = &stderr
		out, err := cmd.Output()
		var d document
		if err != nil || json.Unmarshal(out, &d) != nil {
			t.Fatalf("%v: %v\n%s%s", args, err, out, stderr.String())
		}
		return d
	}
	if d := cli("list"); len(d.Portals) != 1 || d.Portals[0].ID != id {
		t.Fatalf("list: %+v", d.Portals)
	}
	if d := cli("stop", "web", "--wait"); d.Wait == nil || !d.Wait.Satisfied {
		t.Fatalf("stop: %+v", d)
	}
	if d := cli("edit", "web", "8080", "--wait"); d.Wait == nil || !d.Wait.Satisfied {
		t.Fatalf("edit: %+v", d)
	}
	if d := cli("status", id); d.Portal.DesiredState != portal.DesiredStateStopped || d.Portal.Destination.Port != 8080 {
		t.Fatalf("status: %+v", d.Portal)
	}
	if d := cli("remove", "web", "--yes", "--wait"); d.Wait == nil || !d.Wait.Satisfied {
		t.Fatalf("remove: %+v", d)
	}
	if d := cli("list"); len(d.Portals) != 0 {
		t.Fatalf("list after remove: %+v", d.Portals)
	}
}

// seed waits for the service and creates a Portal, which the CLI cannot.
func seed(t *testing.T, runtimeDir string) string {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	endpoint, err := ipc.EndpointIn(runtimeDir, ipc.Test)
	if err != nil {
		t.Fatal(err)
	}
	var c *management.Client
	for {
		if c, err = management.Dial(ctx, endpoint); err == nil {
			break
		}
		if errors.Is(ctx.Err(), context.DeadlineExceeded) {
			t.Fatal("service never answered:", err)
		}
		time.Sleep(50 * time.Millisecond)
	}
	defer c.Close()
	mutate := func(method string, params any) management.Receipt {
		var snap service.Snapshot
		if err := c.Call(ctx, "getSnapshot", nil, nil, &snap); err != nil {
			t.Fatal(err)
		}
		var receipt management.Receipt
		m := &management.Mutation{RequestID: newRequestID(), IssuedAt: time.Now(), ExpectedRevision: snap.Revision}
		if err := c.Call(ctx, method, m, params, &receipt); err != nil {
			t.Fatal(method, err)
		}
		return receipt
	}
	mutate("setOperationalLogging", service.SetOperationalLoggingParams{Logging: installation.LoggingDisabled})
	return mutate("createPortal", service.CreatePortalParams{
		Name:         "web",
		Destination:  portal.Destination{Kind: portal.DestinationLocalApp, Port: 3000},
		PublicAccess: portal.PublicAccessModePrivate,
	}).PortalID
}
