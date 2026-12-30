package service

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/chrisbanes/portico/helper/internal/installation"
	"github.com/chrisbanes/portico/helper/internal/portal"
)

func (h *harness) makePublic(id string) {
	h.t.Helper()
	if _, err := h.session.SetPublicAccess(h.req(), SetPublicAccessParams{PortalID: id, PublicAccess: portal.PublicAccessModePublic, Confirmed: true}); err != nil {
		h.t.Fatal(err)
	}
	h.settle()
}

func publicStatus(status portal.PublicAccessStatus) portal.StatusEvent {
	s := online("hermes", "one.ts.net", "tailnet-a")
	s.PublicAccessStatus = status
	return s
}

func (h *harness) publicAccess(id string) portal.PublicAccessStatus {
	h.t.Helper()
	p := h.portal(id)
	if p == nil || p.Connection == nil {
		h.t.Fatal("the Portal has no connection")
	}
	return p.Connection.PublicAccessStatus
}

func TestSetPublicAccessRefusals(t *testing.T) {
	h := newHarness(t)
	h.chooseLogging(installation.LoggingEnabled)
	local := h.create("local", localApp(1))
	remote := h.create("remote", remoteApp("app.example.com", 443))
	removing := h.create("removing", localApp(2))
	h.factory.set(func(f *fakeFactory) { f.removeErr = errors.New("remove failed") })
	if _, err := h.session.RemovePortal(h.req(), RemovePortalParams{PortalID: removing, Confirmed: true}); err != nil {
		t.Fatal(err)
	}
	h.settle()
	revision := h.session.GetSnapshot().Revision
	for name, test := range map[string]struct {
		params SetPublicAccessParams
		want   Error
	}{
		"unknown mode":        {SetPublicAccessParams{local, "funnel", true}, Error{Code: CodeInvalidRequest, Field: "publicAccess"}},
		"missing mode":        {SetPublicAccessParams{local, "", true}, Error{Code: CodeInvalidRequest, Field: "publicAccess"}},
		"unconfirmed":         {SetPublicAccessParams{local, portal.PublicAccessModePublic, false}, Error{Code: CodeConfirmationRequired}},
		"unknown Portal":      {SetPublicAccessParams{newUUID(), portal.PublicAccessModePublic, true}, Error{Code: CodeNotFound}},
		"Remote App":          {SetPublicAccessParams{remote, portal.PublicAccessModePublic, true}, Error{Code: CodeNotAvailable, Field: "publicAccess", PortalID: remote}},
		"removing":            {SetPublicAccessParams{removing, portal.PublicAccessModePublic, true}, Error{Code: CodeNotAvailable, PortalID: removing}},
		"removing to private": {SetPublicAccessParams{removing, portal.PublicAccessModePrivate, false}, Error{Code: CodeNotAvailable, PortalID: removing}},
	} {
		if name == "unknown Portal" {
			test.want.PortalID = test.params.PortalID
		}
		_, err := h.session.SetPublicAccess(h.req(), test.params)
		var got *Error
		if !errors.As(err, &got) || *got != test.want {
			t.Errorf("%s: error = %+v, want %+v", name, err, test.want)
		}
	}
	stale := h.req()
	stale.ExpectedRevision--
	_, err := h.session.SetPublicAccess(stale, SetPublicAccessParams{local, portal.PublicAccessModePublic, true})
	wantCode(t, err, CodeRevisionConflict)
	if got := h.session.GetSnapshot().Revision; got != revision {
		t.Fatalf("refusals moved the revision from %d to %d", revision, got)
	}
	if p := h.portal(local); p.PublicAccess != portal.PublicAccessModePrivate {
		t.Fatal("a refusal made the Portal public")
	}
}

func TestSetPublicAccessIsIdempotentIntent(t *testing.T) {
	h := newHarness(t)
	h.chooseLogging(installation.LoggingEnabled)
	id := h.create("hermes", localApp(1))
	req := h.req()
	params := SetPublicAccessParams{id, portal.PublicAccessModePublic, true}
	first, err := h.session.SetPublicAccess(req, params)
	if err != nil || first.Outcome != OutcomeAccepted {
		t.Fatalf("make public = %+v, %v", first, err)
	}
	if repeat, err := h.session.SetPublicAccess(req, params); err != nil || repeat != first {
		t.Fatalf("repeat = %+v, %v; want %+v", repeat, err, first)
	}
	params.Confirmed = false
	_, err = h.session.SetPublicAccess(req, params)
	wantCode(t, err, CodeRequestConflict)
	params.Confirmed = true
	if same, err := h.session.SetPublicAccess(h.req(), params); err != nil || same.Outcome != OutcomeNoOp {
		t.Fatalf("same mode = %+v, %v; want a no-op", same, err)
	}
	h.settle()
	if got := h.factory.runtime().publicAttempt(id); got != 1 {
		t.Fatalf("attempts = %d, want 1", got)
	}
	// Private needs no confirmation.
	if _, err := h.session.SetPublicAccess(h.req(), SetPublicAccessParams{PortalID: id, PublicAccess: portal.PublicAccessModePrivate}); err != nil {
		t.Fatal(err)
	}
	if h.disk().Installation.Portals[0].PublicAccess != portal.PublicAccessModePrivate {
		t.Fatal("make private was not saved")
	}
}

// TestAcceptedPublicCreateKeepsItsReceipt: services before setPublicAccess
// accepted public creates, whose clients may still ask for the outcome.
func TestAcceptedPublicCreateKeepsItsReceipt(t *testing.T) {
	h := newHarness(t)
	h.chooseLogging(installation.LoggingEnabled)
	req, params := h.req(), CreatePortalParams{Name: "x", Destination: localApp(1), PublicAccess: portal.PublicAccessModePublic}
	accepted, err := h.engine.mutate(OpCreatePortal, req, params, func(*State, time.Time) (change, error) { return accepted(newUUID()), nil })
	if err != nil {
		t.Fatal(err)
	}
	if repeat, err := h.session.CreatePortal(req, params); err != nil || repeat != accepted {
		t.Fatalf("repeat = %+v, %v; want %+v", repeat, err, accepted)
	}
}

func TestPublicAccessStatusFollowsTheNewestAttempt(t *testing.T) {
	h := newHarness(t)
	h.chooseLogging(installation.LoggingEnabled)
	id := h.create("hermes", localApp(1))
	rt := h.factory.runtime()
	rt.emitStatus(id, publicStatus(portal.PublicAccessStatusOff))

	if _, err := h.session.SetPublicAccess(h.req(), SetPublicAccessParams{id, portal.PublicAccessModePublic, true}); err != nil {
		t.Fatal(err)
	}
	if got := h.publicAccess(id); got != portal.PublicAccessStatusPublishing {
		t.Fatalf("status at acceptance = %q, want publishing", got)
	}
	// An event from before the request says nothing about it.
	rt.emitStatusOf(id, 0, publicStatus(portal.PublicAccessStatusOff))
	if got := h.publicAccess(id); got != portal.PublicAccessStatusPublishing {
		t.Fatalf("status after a stale event = %q, want publishing", got)
	}
	h.settle()

	retry := func() error {
		_, err := h.session.RetryPublicAccess(h.req(), RetryPublicAccessParams{PortalID: id})
		return err
	}
	wantCode(t, retry(), CodeNotAvailable) // Publishing
	rt.emitStatus(id, publicStatus(portal.PublicAccessStatusEnabled))
	wantCode(t, retry(), CodeNotAvailable)
	rt.emitStatus(id, publicStatus(portal.PublicAccessStatusBlocked))
	if err := retry(); err != nil {
		t.Fatal(err)
	}
	rt.emitStatusOf(id, 1, publicStatus(portal.PublicAccessStatusBlocked))
	if got := h.publicAccess(id); got != portal.PublicAccessStatusPublishing {
		t.Fatalf("status after a stale Blocked = %q, want publishing", got)
	}
	h.settle()
	if got := rt.publicAttempt(id); got != 2 {
		t.Fatalf("attempt = %d, want 2", got)
	}
	rt.emitStatus(id, publicStatus(portal.PublicAccessStatusEnabled))

	// Make private keeps Enabled until the runtime has closed the listener.
	if _, err := h.session.SetPublicAccess(h.req(), SetPublicAccessParams{PortalID: id, PublicAccess: portal.PublicAccessModePrivate}); err != nil {
		t.Fatal(err)
	}
	h.settle()
	if got := h.publicAccess(id); got != portal.PublicAccessStatusEnabled {
		t.Fatalf("status before the listener closed = %q, want enabled", got)
	}
	rt.emitStatus(id, publicStatus(portal.PublicAccessStatusOff))
	if got := h.publicAccess(id); got != portal.PublicAccessStatusOff {
		t.Fatalf("status = %q, want off", got)
	}
	wantCode(t, retry(), CodeNotAvailable)
}

func TestRetryPublicAccessNeedsARuntime(t *testing.T) {
	h := newHarness(t)
	h.chooseLogging(installation.LoggingEnabled)
	id := h.create("hermes", localApp(1))
	h.makePublic(id)
	h.factory.runtime().emitStatus(id, publicStatus(portal.PublicAccessStatusBlocked))
	h.engine.mu.Lock()
	h.engine.failure = runtimeFailureClose
	h.engine.mu.Unlock()
	_, err := h.session.RetryPublicAccess(h.req(), RetryPublicAccessParams{PortalID: id})
	wantCode(t, err, CodeRuntimeUnavailable)
}

func TestStoppedPortalSwitchesAndRestartRestoresPublic(t *testing.T) {
	h := newHarness(t)
	h.chooseLogging(installation.LoggingEnabled)
	id := h.create("hermes", localApp(1))
	h.factory.runtime().emitStatus(id, publicStatus(portal.PublicAccessStatusOff))
	setState := func(state portal.DesiredState) {
		t.Helper()
		if _, err := h.session.SetDesiredState(h.req(), SetDesiredStateParams{PortalID: id, State: state}); err != nil {
			t.Fatal(err)
		}
		h.settle()
	}
	setState(portal.DesiredStateStopped)
	h.makePublic(id)
	if got := h.publicAccess(id); got != portal.PublicAccessStatusOff {
		t.Fatalf("stopped Portal status = %q, want off", got)
	}
	setState(portal.DesiredStateEnabled)
	if c := h.factory.runtime().lastReconcile()[0]; c.PublicAccess != portal.PublicAccessModePublic || c.DesiredState != portal.DesiredStateEnabled {
		t.Fatalf("config after Start = %+v, want public", c)
	}
	h.factory.runtime().emitStatus(id, publicStatus(portal.PublicAccessStatusEnabled))
	setState(portal.DesiredStateStopped)
	if got := h.publicAccess(id); got != portal.PublicAccessStatusOff {
		t.Fatalf("status after Stop = %q, want off", got)
	}
	setState(portal.DesiredStateEnabled)
	h.restart()
	if c := h.factory.runtime().lastReconcile()[0]; c.PublicAccess != portal.PublicAccessModePublic {
		t.Fatalf("config after a restart = %+v, want public", c)
	}
	h.factory.runtime().emitStatus(id, publicStatus(portal.PublicAccessStatusEnabled))
	if got := h.publicAccess(id); got != portal.PublicAccessStatusEnabled {
		t.Fatalf("status after a restart = %q, want enabled", got)
	}
}

// funnelNode is Online; ListenFunnel fails while denied is set.
type funnelNode struct {
	onlineNode
	denied atomic.Bool
}

const funnelErrorText = "Funnel not available; see https://tailscale.com/s/no-funnel"

func (n *funnelNode) Status(context.Context) (portal.Status, error) {
	status := n.status()
	status.FunnelPermitted = true
	return status, nil
}

func (n *funnelNode) ListenFunnel(context.Context) (net.Listener, error) {
	if n.denied.Load() {
		return nil, errors.New(funnelErrorText)
	}
	return net.Listen("tcp", "127.0.0.1:0")
}

func TestRealRuntimePublicAccess(t *testing.T) {
	node := &funnelNode{}
	node.denied.Store(true)
	var nodes atomic.Int32
	h := newHarness(t, func(h *harness) {
		h.opts.RuntimeFactory = func(stateRoot string, _ installation.Logging) (Runtime, error) {
			return portal.NewRuntime(stateRoot, func(string, string) portal.Node { nodes.Add(1); return node }), nil
		}
	})
	h.chooseLogging(installation.LoggingEnabled)
	id := h.create("hermes", localApp(8787))
	h.makePublic(id)
	p := h.portal(id)
	if p.Connection.PublicAccessStatus != portal.PublicAccessStatusBlocked || p.Problem != "" || !p.Availability[OpOpenPortalURL].Available {
		t.Fatalf("denied Portal = %+v, connection %+v", p, p.Connection)
	}
	data, _ := json.Marshal(h.session.GetSnapshot())
	report, err := h.session.GetDiagnostics("")
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(data), "Funnel") || strings.Contains(string(data), "tailscale.com") {
		t.Fatalf("the raw Funnel error is exposed in snapshot: %s", data)
	}
	for _, raw := range []string{funnelErrorText, "Funnel not available", "tailscale.com", "no-funnel"} {
		if strings.Contains(report, raw) {
			t.Fatalf("the raw Funnel error %q is exposed in diagnostics:\n%s", raw, report)
		}
	}
	for _, want := range []string{
		"  Public Access: public\n",
		"  Public Access status: blocked\n",
		"  Public Access guidance: " + publicAccessBlockedGuidance + "\n",
	} {
		if !strings.Contains(report, want) {
			t.Fatalf("blocked diagnostics missing %q:\n%s", want, report)
		}
	}
	node.denied.Store(false)
	if _, err := h.session.RetryPublicAccess(h.req(), RetryPublicAccessParams{PortalID: id}); err != nil {
		t.Fatal(err)
	}
	h.settle()
	if got := h.publicAccess(id); got != portal.PublicAccessStatusEnabled {
		t.Fatalf("status after the retry = %q, want enabled", got)
	}
	report, err = h.session.GetDiagnostics(id)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		"  Public Access: public\n",
		"  Public Access status: enabled\n",
		"  Public Access guidance: " + publicAccessEnabledGuidance + "\n",
	} {
		if !strings.Contains(report, want) {
			t.Fatalf("enabled diagnostics missing %q:\n%s", want, report)
		}
	}
	if _, err := h.session.SetPublicAccess(h.req(), SetPublicAccessParams{PortalID: id, PublicAccess: portal.PublicAccessModePrivate}); err != nil {
		t.Fatal(err)
	}
	h.settle()
	if got := h.publicAccess(id); got != portal.PublicAccessStatusOff || nodes.Load() != 1 {
		t.Fatalf("status = %q on %d nodes, want off on the original one", got, nodes.Load())
	}
	report, err = h.session.GetDiagnostics(id)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(report, "  Public Access: private\n  Public Access status: off\n") {
		t.Fatalf("private diagnostics = \n%s", report)
	}
	if strings.Contains(report, "Public Access guidance:") {
		t.Fatalf("private diagnostics should not include guidance:\n%s", report)
	}

	// Cover remaining Public Access statuses and freshness rules in diagnostics.
	for name, tc := range map[string]struct {
		portal     PortalSnapshot
		want       []string
		wantAbsent []string
	}{
		"public no connection": {
			portal:     PortalSnapshot{Name: "p", PublicAccess: portal.PublicAccessModePublic},
			want:       []string{"  Public Access: public\n", "  Public Access status: unknown\n"},
			wantAbsent: []string{"Public Access guidance:"},
		},
		"public publishing": {
			portal: PortalSnapshot{
				Name:         "p",
				PublicAccess: portal.PublicAccessModePublic,
				Connection:   &Connection{State: portal.StateOnline, PublicAccessStatus: portal.PublicAccessStatusPublishing, Freshness: freshnessCurrent},
			},
			want:       []string{"  Public Access: public\n", "  Public Access status: publishing\n"},
			wantAbsent: []string{"Public Access guidance:"},
		},
		"public off": {
			portal: PortalSnapshot{
				Name:         "p",
				PublicAccess: portal.PublicAccessModePublic,
				Connection:   &Connection{State: portal.StateStopped, PublicAccessStatus: portal.PublicAccessStatusOff, Freshness: freshnessLastKnown},
			},
			want:       []string{"  Public Access: public\n", "  Public Access status: off\n"},
			wantAbsent: []string{"Public Access guidance:"},
		},
		"public blocked lastKnown has no guidance": {
			portal: PortalSnapshot{
				Name:         "p",
				PublicAccess: portal.PublicAccessModePublic,
				Connection:   &Connection{State: portal.StateOnline, PublicAccessStatus: portal.PublicAccessStatusBlocked, Freshness: freshnessLastKnown},
			},
			want:       []string{"  Public Access: public\n", "  Public Access status: blocked\n"},
			wantAbsent: []string{"Public Access guidance:"},
		},
		"public enabled lastKnown keeps guidance": {
			portal: PortalSnapshot{
				Name:         "p",
				PublicAccess: portal.PublicAccessModePublic,
				Connection:   &Connection{State: portal.StateOnline, PublicAccessStatus: portal.PublicAccessStatusEnabled, Freshness: freshnessLastKnown},
			},
			want: []string{
				"  Public Access: public\n",
				"  Public Access status: enabled\n",
				"  Public Access guidance: " + publicAccessEnabledGuidance + "\n",
			},
		},
	} {
		got := renderDiagnostics(Snapshot{Version: 1, Portals: []PortalSnapshot{tc.portal}})
		for _, want := range tc.want {
			if !strings.Contains(got, want) {
				t.Errorf("%s: missing %q in:\n%s", name, want, got)
			}
		}
		for _, absent := range tc.wantAbsent {
			if strings.Contains(got, absent) {
				t.Errorf("%s: unexpected %q in:\n%s", name, absent, got)
			}
		}
	}
}
