package service

import (
	"bytes"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/chrisbanes/portico/helper/internal/installation"
)

const (
	otherID       = "0b7e4c1a-2d3f-4a5b-8c9d-0e1f2a3b4c5d"
	otherOriginal = "0B7E4C1A-2D3F-4A5B-8C9D-0E1F2A3B4C5D"
)

// migratedHarness opens a harness on a root holding two historical Portals,
// hermes and another, with their identities under uppercase names, an orphan
// identity and guard records.
func migratedHarness(t *testing.T) *harness {
	t.Helper()
	h := newHarness(t, func(h *harness) {
		other := `"portals":[{"id":"` + otherOriginal + `","name":"other","destination":{"kind":"localApp","port":9000},` +
			`"publicAccess":"private","createdAt":807692800,"desiredState":"enabled","lifecycle":"active"},`
		source := bytes.Replace(fixture(t, "v5-public-local-app.json"), []byte(`"portals":[`), []byte(other), 1)
		write(t, filepath.Join(h.dir, "installation-v5.json"), source, 0o600)
		writeIdentities(t, h.dir)
		write(t, filepath.Join(h.dir, "tsnet", otherOriginal, "tailscaled.state"), []byte("other-key"), 0o600)
		write(t, filepath.Join(h.dir, guardCopiesDir, "installation-v5.json"), source, 0o600)
	})
	deleteWorkingCopies(h)
	return h
}

// deleteWorkingCopies makes the fake runtime delete an identity as
// portal.Runtime does.
func deleteWorkingCopies(h *harness) {
	h.factory.set(func(f *fakeFactory) {
		f.onRemove = func() {
			if err := os.RemoveAll(filepath.Join(h.store.IdentityRoot(), hermesID)); err != nil {
				h.t.Error(err)
			}
		}
	})
}

func (h *harness) remove(id string) {
	h.t.Helper()
	if _, err := h.session.RemovePortal(h.req(), RemovePortalParams{PortalID: id, Confirmed: true}); err != nil {
		h.t.Fatal(err)
	}
	h.settle()
}

// identityPaths are the root-relative copies of hermes's identity that exist.
func identityPaths(t *testing.T, dir string) []string {
	t.Helper()
	var found []string
	for rel := range snapshot(t, dir, nil) {
		if strings.EqualFold(filepath.Base(rel), hermesID) {
			found = append(found, rel)
		}
	}
	return found
}

// untouched is everything removing hermes must leave byte-identical.
func untouched(t *testing.T, dir string) map[string]string {
	t.Helper()
	return snapshot(t, dir, func(rel string) bool {
		return strings.EqualFold(filepath.Base(rel), hermesID) || filepath.Base(rel) == stateFileName
	})
}

func assertRemoved(t *testing.T, h *harness, id string) {
	t.Helper()
	if h.portal(id) != nil || len(h.disk().Installation.Portals) != 1 {
		t.Fatalf("Portal record kept: %+v", h.portal(id))
	}
	if found := identityPaths(t, h.dir); len(found) != 0 {
		t.Fatalf("identity left at %v", found)
	}
}

func assertRemovalFailed(t *testing.T, h *harness, id string) {
	t.Helper()
	p := h.portal(id)
	if p == nil || p.Problem != ProblemRemovalFailed || !p.Availability[OpRetryRemoval].Available {
		t.Fatalf("removing Portal = %+v, want removal failed", p)
	}
}

func TestRemovingAMigratedPortalDeletesEveryCopy(t *testing.T) {
	h := migratedHarness(t)
	if n := len(identityPaths(t, h.dir)); n != 3 {
		t.Fatalf("copies before removal = %d, want original, checkpoint and working", n)
	}
	before := untouched(t, h.dir)
	h.remove(hermesID)
	assertRemoved(t, h, hermesID)
	if after := untouched(t, h.dir); !reflect.DeepEqual(after, before) {
		t.Fatalf("other files changed: %v -> %v", before, after)
	}
}

func TestRemovingANeverMigratedPortal(t *testing.T) {
	h := newHarness(t)
	h.chooseLogging(installation.LoggingEnabled)
	id := h.create("new", localApp(1))
	working := filepath.Join(h.store.IdentityRoot(), id)
	write(t, filepath.Join(working, "tailscaled.state"), []byte("node-key"), 0o600)
	h.factory.set(func(f *fakeFactory) { f.onRemove = func() { _ = os.RemoveAll(working) } })
	h.remove(id)
	if h.portal(id) != nil {
		t.Fatalf("Portal record kept: %+v", h.portal(id))
	}
	assertGone(t, h.store.IdentityRoot(), id)
}

func TestRemovalFinishesAfterACopyDeletionFails(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root bypasses file permissions")
	}
	for name, finish := range map[string]func(h *harness){
		"retry": func(h *harness) {
			if _, err := h.session.RetryRemoval(h.req(), RetryRemovalParams{PortalID: hermesID}); err != nil {
				h.t.Fatal(err)
			}
			h.settle()
		},
		"reopen": func(h *harness) {
			h.restart()
			h.settle()
		},
	} {
		t.Run(name, func(t *testing.T) {
			h := migratedHarness(t)
			originals := filepath.Join(h.dir, identitiesDir)
			if err := os.Chmod(originals, 0o500); err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = os.Chmod(originals, 0o700) })
			before := untouched(t, h.dir)
			h.remove(hermesID)
			assertRemovalFailed(t, h, hermesID)
			// The working and checkpoint copies are already gone.
			if found := identityPaths(t, h.dir); len(found) != 1 || found[0] != filepath.Join("tsnet", hermesOriginal) {
				t.Fatalf("copies after the failure = %v", found)
			}
			if err := os.Chmod(originals, 0o700); err != nil {
				t.Fatal(err)
			}
			finish(h)
			assertRemoved(t, h, hermesID)
			after := untouched(t, h.dir)
			// Only the mode this test changed differs.
			delete(before, identitiesDir)
			delete(after, identitiesDir)
			if !reflect.DeepEqual(after, before) {
				t.Fatalf("other files changed: %v -> %v", before, after)
			}
		})
	}
}

func TestRemovalRefusesASymlinkedParent(t *testing.T) {
	for _, level := range []string{"tsnet", "service/checkpoints", "checkpoint tsnet"} {
		t.Run(level, func(t *testing.T) {
			h := migratedHarness(t)
			parent := level
			if level == "checkpoint tsnet" {
				parent = path.Join(checkpointsDir, path.Base(h.store.generation), identitiesDir)
			}
			// A relative link inside the root, which os.Root would follow.
			link := filepath.Join(h.dir, parent)
			target := link + "-moved"
			if err := os.Rename(link, target); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(filepath.Base(target), link); err != nil {
				t.Fatal(err)
			}
			before := snapshot(t, target, nil)
			h.remove(hermesID)
			assertRemovalFailed(t, h, hermesID)
			if after := snapshot(t, target, nil); !reflect.DeepEqual(after, before) {
				t.Fatalf("link target changed: %v -> %v", before, after)
			}
			if info, err := os.Lstat(link); err != nil || info.Mode()&fs.ModeSymlink == 0 {
				t.Fatalf("%s is no longer the link: %v", parent, err)
			}
		})
	}
}
