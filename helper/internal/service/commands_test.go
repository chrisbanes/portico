package service

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/chrisbanes/portico/helper/internal/installation"
	"github.com/chrisbanes/portico/helper/internal/portal"
)

func TestAddressedPortalOnly(t *testing.T) {
	h := newHarness(t)
	h.chooseLogging(installation.LoggingEnabled)
	hermes := h.create("hermes", localApp(8787))
	atlas := h.create("atlas", localApp(8788))
	if _, err := h.session.SetDestination(h.req(), SetDestinationParams{PortalID: hermes, Destination: localApp(9000)}); err != nil {
		t.Fatal(err)
	}
	if got := h.portal(atlas); got.Destination != localApp(8788) || got.Name != "atlas" {
		t.Fatalf("unaddressed Portal changed: %+v", got)
	}
	_, err := h.session.SetDestination(h.req(), SetDestinationParams{PortalID: NewUUID(), Destination: localApp(9001)})
	wantCode(t, err, CodeNotFound)
}

func TestDestinationCommit(t *testing.T) {
	h := newHarness(t)
	h.chooseLogging(installation.LoggingEnabled)
	id := h.create("hermes", localApp(8787))
	receipt, err := h.session.SetDestination(h.req(), SetDestinationParams{PortalID: id, Destination: localApp(9000)})
	if err != nil || receipt.Outcome != OutcomeAccepted {
		t.Fatalf("SetDestination = %+v, %v", receipt, err)
	}
	h.settle()
	disk := h.disk().Installation.Portals[0]
	if disk.ID != id || disk.Name != "hermes" || disk.Destination != localApp(9000) {
		t.Fatalf("committed Portal = %+v", disk)
	}
	if last := h.factory.runtime().lastReconcile(); last[0].Destination != localApp(9000) {
		t.Fatalf("runtime destination = %+v", last[0].Destination)
	}

	// Setting the current value records a no-op receipt that same-ID recovery returns.
	req := h.req()
	receipt, err = h.session.SetDestination(req, SetDestinationParams{PortalID: id, Destination: localApp(9000)})
	if err != nil || receipt.Outcome != OutcomeNoOp {
		t.Fatalf("same-value SetDestination = %+v, %v", receipt, err)
	}
	result, err := h.session.GetRequestResult(req.ID, req.IssuedAt)
	if err != nil || result.Receipt == nil || result.Receipt.Outcome != OutcomeNoOp {
		t.Fatalf("GetRequestResult = %+v, %v", result, err)
	}
	_, err = h.session.SetDestination(h.req(), SetDestinationParams{PortalID: id, Destination: localApp(0)})
	wantCode(t, err, CodeInvalidRequest)
}

func TestDestinationKindTransitions(t *testing.T) {
	h := newHarness(t)
	h.chooseLogging(installation.LoggingEnabled)
	id := h.create("hermes", localApp(8787))
	for _, d := range []portal.Destination{remoteApp("app.example.com", 8443), localApp(8787), remoteApp("10.0.0.5", 80)} {
		if _, err := h.session.SetDestination(h.req(), SetDestinationParams{PortalID: id, Destination: d}); err != nil {
			t.Fatalf("SetDestination(%+v): %v", d, err)
		}
		if got := h.portal(id); got.Destination != d || got.ID != id || got.Name != "hermes" {
			t.Fatalf("Portal = %+v, want destination %+v with the same identity", got, d)
		}
	}
}

func TestPublicModeDestinationRestrictions(t *testing.T) {
	h := newHarness(t)
	h.chooseLogging(installation.LoggingEnabled)
	id := h.create("public", localApp(8787))
	h.makePublic(id)
	if p := h.portal(id); p.Availability[OpSelectRemoteApp].Available {
		t.Fatal("a public Portal offers Remote App")
	}
	_, err := h.session.SetDestination(h.req(), SetDestinationParams{PortalID: id, Destination: remoteApp("app.example.com", 443)})
	wantCode(t, err, CodeNotAvailable)
	if _, err := h.session.SetDestination(h.req(), SetDestinationParams{PortalID: id, Destination: localApp(9000)}); err != nil {
		t.Fatalf("a public Portal must accept another Local App: %v", err)
	}
}

func TestAuthoritativeOperationMatrix(t *testing.T) {
	failRemove := errors.New("remove failed")
	h := newHarness(t)
	h.chooseLogging(installation.LoggingEnabled)
	enabled := h.create("enabled", localApp(1))
	stopped := h.create("stopped", localApp(2))
	if _, err := h.session.SetDesiredState(h.req(), SetDesiredStateParams{PortalID: stopped, State: portal.DesiredStateStopped}); err != nil {
		t.Fatal(err)
	}
	remote := h.create("remote", remoteApp("app.example.com", 443))
	public := h.create("public", localApp(4))
	h.makePublic(public)
	h.factory.runtime().emitStatus(public, publicStatus(portal.PublicAccessStatusBlocked))
	removing := h.create("removing", localApp(3))
	h.factory.set(func(f *fakeFactory) { f.removeErr = failRemove })
	if _, err := h.session.RemovePortal(h.req(), RemovePortalParams{PortalID: removing, Confirmed: true}); err != nil {
		t.Fatal(err)
	}
	h.settle()

	want := map[string]map[Operation]Availability{
		enabled: {
			OpStart: {Reason: CodeNotAvailable}, OpStop: {Available: true}, OpSetDestination: {Available: true},
			OpSelectRemoteApp: {Available: true}, OpRemovePortal: {Available: true}, OpRetryRemoval: {Reason: CodeNotAvailable},
			OpMakePublic: {Available: true}, OpMakePrivate: {Reason: CodeNotAvailable}, OpRetryPublicAccess: {Reason: CodeNotAvailable},
		},
		remote: {
			OpMakePublic: {Reason: CodeNotAvailable}, OpMakePrivate: {Reason: CodeNotAvailable}, OpRetryPublicAccess: {Reason: CodeNotAvailable},
		},
		public: {
			OpSelectRemoteApp: {Reason: CodeNotAvailable}, OpSetDestination: {Available: true},
			OpMakePublic: {Reason: CodeNotAvailable}, OpMakePrivate: {Available: true}, OpRetryPublicAccess: {Available: true},
		},
		stopped: {
			OpStart: {Available: true}, OpStop: {Reason: CodeNotAvailable}, OpSetDestination: {Available: true},
			OpRemovePortal: {Available: true}, OpRetryRemoval: {Reason: CodeNotAvailable},
			OpMakePublic: {Available: true}, OpMakePrivate: {Reason: CodeNotAvailable}, OpRetryPublicAccess: {Reason: CodeNotAvailable},
		},
		removing: {
			OpStart: {Reason: CodeNotAvailable}, OpStop: {Reason: CodeNotAvailable}, OpSetDestination: {Reason: CodeNotAvailable},
			OpSelectRemoteApp: {Reason: CodeNotAvailable}, OpRemovePortal: {Reason: CodeNotAvailable}, OpRetryRemoval: {Available: true},
			OpMakePublic: {Reason: CodeNotAvailable}, OpMakePrivate: {Reason: CodeNotAvailable}, OpRetryPublicAccess: {Reason: CodeNotAvailable},
		},
	}
	for id, ops := range want {
		p := h.portal(id)
		for op, a := range ops {
			if p.Availability[op] != a {
				t.Errorf("%s %s = %+v, want %+v", p.Name, op, p.Availability[op], a)
			}
		}
	}
	if p := h.portal(removing); p.Problem != ProblemRemovalFailed || p.Lifecycle != installation.LifecyclePendingRemoval {
		t.Fatalf("removing Portal = %+v", p)
	}
	installationWant := map[Operation]Availability{
		OpCreatePortal: {Available: true}, OpSetOperationalLogging: {Available: true}, OpSetLaunchAtLoginOffer: {Available: true},
		OpResetTailnet: {Reason: CodeNotAvailable}, OpRetryRuntime: {Reason: CodeNotAvailable}, OpDiscoverLocalApps: {Reason: CodeCapabilityUnavailable},
	}
	for op, a := range installationWant {
		if got := h.session.GetSnapshot().Availability[op]; got != a {
			t.Errorf("installation %s = %+v, want %+v", op, got, a)
		}
	}

	// A stale client hint is rechecked server-side.
	_, err := h.session.RemovePortal(h.req(), RemovePortalParams{PortalID: removing, Confirmed: true})
	wantCode(t, err, CodeNotAvailable)
	_, err = h.session.RetryRemoval(h.req(), RetryRemovalParams{PortalID: enabled})
	wantCode(t, err, CodeNotAvailable)
	_, err = h.session.RetryRuntime(h.req())
	wantCode(t, err, CodeNotAvailable)
	_, err = h.session.ResetTailnet(h.req(), ResetTailnetParams{Confirmed: true})
	wantCode(t, err, CodeNotAvailable)

	// A Portal awaiting rejection cleanup offers nothing.
	rt := h.factory.runtime()
	rt.emitStatus(enabled, online("enabled", "one.ts.net", "tailnet-a"))
	h.factory.set(func(f *fakeFactory) { f.removeErr = errors.New("cleanup failed") })
	rt.emitStatus(stopped, online("stopped", "two.ts.net", "tailnet-b"))
	h.settle()
	rejected := h.portal(stopped)
	if rejected.Lifecycle != installation.LifecyclePendingTailnetRejection {
		t.Fatalf("Portal = %+v, want pending rejection", rejected)
	}
	for op, a := range rejected.Availability {
		if a.Available {
			t.Errorf("pending-rejection Portal offers %s", op)
		}
	}

	// With no runtime, a failed removal reports why it cannot be retried.
	h.factory.set(func(f *fakeFactory) { f.buildErr = errors.New("no runtime") })
	h.chooseLogging(installation.LoggingDisabled)
	if got := h.portal(removing).Availability[OpRetryRemoval]; got.Reason != CodeRuntimeUnavailable {
		t.Fatalf("retryRemoval without a runtime = %+v", got)
	}
	if got := h.session.GetSnapshot().Availability[OpRetryRuntime]; !got.Available {
		t.Fatalf("retryRuntime = %+v, want available", got)
	}
}

func TestDurableRemovalAndRetry(t *testing.T) {
	failRemove := errors.New("remove failed")
	h := newHarness(t)
	h.chooseLogging(installation.LoggingEnabled)
	id := h.create("hermes", localApp(8787))
	h.factory.runtime().emitStatus(id, online("hermes", "one.ts.net", "tailnet-a"))
	h.factory.set(func(f *fakeFactory) { f.removeErr = failRemove })

	_, err := h.session.RemovePortal(h.req(), RemovePortalParams{PortalID: id})
	wantCode(t, err, CodeConfirmationRequired)
	if _, err := h.session.RemovePortal(h.req(), RemovePortalParams{PortalID: id, Confirmed: true}); err != nil {
		t.Fatal(err)
	}
	h.settle()
	removes := h.factory.callsNamed("remove:" + id)
	if len(removes) != 1 {
		t.Fatalf("RemovePortal calls = %d", len(removes))
	}
	at := removes[0].state.Installation.Portals[0]
	if at.Lifecycle != installation.LifecyclePendingRemoval || at.RemovalAssignedName == nil || *at.RemovalAssignedName != "hermes" {
		t.Fatalf("on-disk record at RemovePortal = %+v", at)
	}
	reconciles := h.factory.callsNamed("reconcile")
	last := reconciles[len(reconciles)-1].state
	if last.Installation.Portals[0].Lifecycle != installation.LifecyclePendingRemoval || len(h.factory.runtime().lastReconcile()) != 0 {
		t.Fatal("removal ran before a reconcile excluded the durable removing Portal")
	}
	if p := h.portal(id); p == nil || p.Problem != ProblemRemovalFailed || !p.Availability[OpRetryRemoval].Available {
		t.Fatalf("failed removal = %+v", p)
	}
	assertRemovalName := func() {
		t.Helper()
		if p := h.portal(id); p.RemovalAssignedName == nil || *p.RemovalAssignedName != "hermes" {
			t.Fatalf("removing Portal's recorded device name = %v", p.RemovalAssignedName)
		}
		if report, _ := h.session.GetDiagnostics(id); !strings.Contains(report, "Removing Tailscale device: hermes") {
			t.Fatalf("diagnostics lack the removing device name:\n%s", report)
		}
	}
	assertRemovalName()

	// A restart gives one automatic attempt; the record survives its failure.
	h.restart()
	assertRemovalName()
	if n := len(h.factory.callsNamed("remove:" + id)); n != 2 {
		t.Fatalf("RemovePortal calls after restart = %d, want 2", n)
	}
	h.settle()
	if n := len(h.factory.callsNamed("remove:" + id)); n != 2 {
		t.Fatal("a failed removal retried without retryRemoval")
	}

	// The record leaves only after a durable save.
	failSave := false
	h.factory.set(func(f *fakeFactory) {
		f.removeErr = nil
		f.onRemove = func() { failSave = true }
	})
	h.stop()
	h.storeOpt = Options{Hook: func(p Phase) error {
		if failSave && p == PhaseCommitRename {
			return errors.New("injected")
		}
		return nil
	}}
	h.start()
	if p := h.portal(id); p == nil || p.Problem != ProblemRemovalFailed {
		t.Fatalf("record after a failed final save = %+v", p)
	}
	h.storeOpt = Options{}
	h.factory.set(func(f *fakeFactory) { f.onRemove = nil; f.removeErr = failRemove })
	h.restart()

	h.factory.set(func(f *fakeFactory) { f.removeErr = nil })
	if _, err := h.session.RetryRemoval(h.req(), RetryRemovalParams{PortalID: id}); err != nil {
		t.Fatal(err)
	}
	h.settle()
	if h.portal(id) != nil || len(h.disk().Installation.Portals) != 0 {
		t.Fatal("retried removal did not drop the record")
	}
	for _, rt := range h.factory.runtimes[1:] {
		for _, configs := range rt.reconciles {
			if slices.ContainsFunc(configs, func(c portal.Config) bool { return c.ID == id }) {
				t.Fatal("a retry re-enabled the removing Portal")
			}
		}
	}
}

func TestPendingCleanupRetainsRecord(t *testing.T) {
	h := newHarness(t)
	h.chooseLogging(installation.LoggingEnabled)
	keep := h.create("keep", localApp(1))
	rejected := h.create("rejected", localApp(2))
	rt := h.factory.runtime()
	rt.emitStatus(keep, online("keep", "one.ts.net", "tailnet-a"))
	h.factory.set(func(f *fakeFactory) { f.removeErr = errors.New("cleanup failed") })
	rt.emitStatus(rejected, online("rejected", "two.ts.net", "tailnet-b"))
	h.settle()
	if p := h.portal(rejected); p == nil || p.Lifecycle != installation.LifecyclePendingTailnetRejection || p.Problem != ProblemCleanupFailed {
		t.Fatalf("rejected Portal after failed cleanup = %+v", p)
	}
	h.factory.set(func(f *fakeFactory) { f.removeErr = nil })
	h.restart()
	if h.portal(rejected) != nil {
		t.Fatal("pending cleanup did not resume after restart")
	}
	if h.portal(keep) == nil {
		t.Fatal("cleanup removed an unrelated Portal")
	}
}

func TestRejectionRemoveAlertsAndReset(t *testing.T) {
	h := newHarness(t)
	h.chooseLogging(installation.LoggingEnabled)
	keep := h.create("keep", localApp(1))
	rejected := h.create("rejected", localApp(2))
	rt := h.factory.runtime()

	rt.emitStatus(keep, online("keep", "one.ts.net", "tailnet-a"))
	if b := h.disk().Installation.Binding; b == nil || b.Name != "tailnet-a" || b.MagicDNSSuffix != "one.ts.net" {
		t.Fatalf("binding = %+v", b)
	}
	rt.emitStatus(rejected, online("rejected", "two.ts.net", "tailnet-b"))
	h.settle()
	cleanups := h.factory.callsNamed("remove:" + rejected)
	if len(cleanups) != 1 {
		t.Fatalf("cleanup calls = %d", len(cleanups))
	}
	if i := portalIndex(&cleanups[0].state, rejected); i < 0 || cleanups[0].state.Installation.Portals[i].Lifecycle != installation.LifecyclePendingTailnetRejection {
		t.Fatal("cleanup ran before the rejection was durable")
	}
	if last := rt.lastReconcile(); len(last) != 1 || last[0].ID != keep {
		t.Fatalf("reconcile after rejection = %+v, want only the unrelated Portal", last)
	}
	snapshot := h.session.GetSnapshot()
	if len(snapshot.Alerts) != 1 || h.portal(rejected) != nil {
		t.Fatalf("snapshot after cleanup = %+v", snapshot)
	}
	alert := snapshot.Alerts[0]
	if alert.PortalName != "rejected" || *alert.AssignedName != "rejected" || *alert.ExpectedMagicDNSSuffix != "one.ts.net" || *alert.RejectedMagicDNSSuffix != "two.ts.net" {
		t.Fatalf("alert = %+v", alert)
	}
	if !snapshot.TailnetBound || snapshot.TailnetMagicDNSSuffix != "one.ts.net" {
		t.Fatalf("binding facts = %+v", snapshot)
	}

	if _, err := h.session.DismissAlert(h.req(), DismissAlertParams{AlertID: alert.ID}); err != nil {
		t.Fatal(err)
	}
	if len(h.disk().Installation.Alerts) != 0 {
		t.Fatal("alert not dismissed")
	}
	_, err := h.session.DismissAlert(h.req(), DismissAlertParams{AlertID: alert.ID})
	wantCode(t, err, CodeNotFound)

	_, err = h.session.ResetTailnet(h.req(), ResetTailnetParams{Confirmed: true})
	wantCode(t, err, CodeNotAvailable)
	if _, err := h.session.RemovePortal(h.req(), RemovePortalParams{PortalID: keep, Confirmed: true}); err != nil {
		t.Fatal(err)
	}
	h.settle()
	_, err = h.session.ResetTailnet(h.req(), ResetTailnetParams{})
	wantCode(t, err, CodeConfirmationRequired)
	if _, err := h.session.ResetTailnet(h.req(), ResetTailnetParams{Confirmed: true}); err != nil {
		t.Fatal(err)
	}
	if h.disk().Installation.Binding != nil {
		t.Fatal("binding not reset")
	}
}

func TestRejectionEvidenceIsSanitized(t *testing.T) {
	h := newHarness(t)
	h.chooseLogging(installation.LoggingEnabled)
	keep := h.create("keep", localApp(1))
	rejected := h.create("rejected", localApp(2))
	rt := h.factory.runtime()
	rt.emitStatus(keep, online("keep", "one.ts.net", "tailnet-a"))
	hostile := online("Bad Name", "two.ts.net", "tailnet-b")
	hostile.MagicDNSSuffix = "evil.example"
	rt.emitStatus(rejected, hostile)
	h.settle()
	alerts := h.disk().Installation.Alerts
	if len(alerts) != 1 || alerts[0].AssignedName != nil || alerts[0].RejectedMagicDNSSuffix != nil {
		t.Fatalf("alert evidence = %+v", alerts)
	}
}

func TestLoginOfferTransitionsAndRecovery(t *testing.T) {
	type step = installation.LaunchAtLoginOffer
	const (
		notOffered = installation.OfferNotOffered
		presented  = installation.OfferPresented
		accepted   = installation.OfferAccepted
		declined   = installation.OfferDeclined
	)
	for _, tc := range []struct {
		from, to step
		want     Outcome
	}{
		{notOffered, presented, OutcomeAccepted}, {notOffered, accepted, OutcomeAccepted}, {notOffered, declined, ""},
		{presented, accepted, OutcomeAccepted}, {presented, declined, OutcomeAccepted}, {presented, presented, OutcomeNoOp},
		{declined, accepted, OutcomeAccepted}, {declined, presented, ""}, {declined, declined, OutcomeNoOp},
		{accepted, presented, ""}, {accepted, declined, ""}, {accepted, accepted, OutcomeNoOp},
	} {
		t.Run(string(tc.from)+"->"+string(tc.to), func(t *testing.T) {
			h := newHarness(t)
			path := map[step][]step{notOffered: nil, presented: {presented}, accepted: {accepted}, declined: {presented, declined}}
			for _, s := range path[tc.from] {
				if _, err := h.session.SetLaunchAtLoginOffer(h.req(), SetLaunchAtLoginOfferParams{State: s}); err != nil {
					t.Fatal(err)
				}
			}
			req := h.req()
			receipt, err := h.session.SetLaunchAtLoginOffer(req, SetLaunchAtLoginOfferParams{State: tc.to})
			if tc.want == "" {
				wantCode(t, err, CodeNotAvailable)
				if h.disk().Installation.LaunchAtLoginOffer != tc.from {
					t.Fatal("an invalid transition changed the offer")
				}
				return
			}
			if err != nil || receipt.Outcome != tc.want || h.disk().Installation.LaunchAtLoginOffer != tc.to {
				t.Fatalf("SetLaunchAtLoginOffer = %+v, %v", receipt, err)
			}
			// Same-ID recovery returns the original receipt, also after a restart.
			h.restart()
			again, err := h.session.SetLaunchAtLoginOffer(req, SetLaunchAtLoginOfferParams{State: tc.to})
			if err != nil || again != receipt {
				t.Fatalf("recovery = %+v, %v; want %+v", again, err, receipt)
			}
		})
	}
	t.Run("not offered on this service", func(t *testing.T) {
		h := newHarness(t, func(h *harness) { h.opts.LaunchAtLoginOfferCapable = false })
		_, err := h.session.SetLaunchAtLoginOffer(h.req(), SetLaunchAtLoginOfferParams{State: presented})
		wantCode(t, err, CodeCapabilityUnavailable)
		if h.session.GetSnapshot().Availability[OpSetLaunchAtLoginOffer].Reason != CodeCapabilityUnavailable {
			t.Fatal("availability does not report the missing capability")
		}
	})
	t.Run("notOffered is not a requestable state", func(t *testing.T) {
		h := newHarness(t)
		_, err := h.session.SetLaunchAtLoginOffer(h.req(), SetLaunchAtLoginOfferParams{State: notOffered})
		wantCode(t, err, CodeInvalidRequest)
	})
}

func TestLoggingRuntimeReconfigurationAndFailure(t *testing.T) {
	t.Run("preference commits before the old runtime closes", func(t *testing.T) {
		h := newHarness(t)
		h.chooseLogging(installation.LoggingEnabled)
		id := h.create("hermes", localApp(1))
		h.chooseLogging(installation.LoggingDisabled)
		closes := h.factory.callsNamed("close")
		if len(closes) != 1 || closes[0].state.Installation.Logging != installation.LoggingDisabled {
			t.Fatalf("close calls = %+v", closes)
		}
		names := h.factory.callNames()
		if i, j := slices.Index(names, "close"), slices.Index(names, "build:disabled"); i < 0 || j < i {
			t.Fatalf("calls = %v, want close before the new build", names)
		}
		if last := h.factory.runtime().lastReconcile(); h.factory.runtime().logging != installation.LoggingDisabled || len(last) != 1 || last[0].ID != id {
			t.Fatal("the new runtime was not reconciled with the new logging value")
		}
		// Choosing the current value is a no-op and leaves the runtime alone.
		receipt, err := h.session.SetOperationalLogging(h.req(), SetOperationalLoggingParams{Logging: installation.LoggingDisabled})
		h.settle()
		if err != nil || receipt.Outcome != OutcomeNoOp || len(h.factory.callsNamed("close")) != 1 {
			t.Fatalf("same-value logging = %+v, %v", receipt, err)
		}
	})
	t.Run("a commit failure leaves the runtime untouched", func(t *testing.T) {
		var fail bool
		h := newHarness(t, func(h *harness) {
			h.storeOpt = Options{Hook: func(p Phase) error {
				if fail && p == PhaseCommitWrite {
					return errors.New("injected")
				}
				return nil
			}}
		})
		h.chooseLogging(installation.LoggingEnabled)
		fail = true
		_, err := h.session.SetOperationalLogging(h.req(), SetOperationalLoggingParams{Logging: installation.LoggingDisabled})
		wantCode(t, err, CodePersistenceUnavailable)
		h.settle()
		if len(h.factory.callsNamed("close")) != 0 || len(h.factory.callsNamed("build:disabled")) != 0 {
			t.Fatal("the runtime was reconfigured without a durable preference")
		}
	})
	t.Run("factory failure is visible and recoverable", func(t *testing.T) {
		h := newHarness(t)
		h.factory.set(func(f *fakeFactory) { f.buildErr = errors.New("no runtime") })
		h.chooseLogging(installation.LoggingEnabled)
		snapshot := h.session.GetSnapshot()
		if snapshot.Service.Runtime != runtimeUnavailable || !snapshot.Availability[OpRetryRuntime].Available {
			t.Fatalf("snapshot after factory failure = %+v", snapshot.Service)
		}
		h.factory.set(func(f *fakeFactory) { f.buildErr = nil })
		if _, err := h.session.RetryRuntime(h.req()); err != nil {
			t.Fatal(err)
		}
		h.settle()
		if h.session.GetSnapshot().Service.Runtime != runtimeRunning {
			t.Fatal("retryRuntime did not rebuild the runtime")
		}
	})
	t.Run("a failed close blocks replacement", func(t *testing.T) {
		h := newHarness(t)
		h.chooseLogging(installation.LoggingEnabled)
		h.factory.set(func(f *fakeFactory) { f.closeErr = errors.New("still running") })
		h.chooseLogging(installation.LoggingDisabled)
		if len(h.factory.callsNamed("build:disabled")) != 0 || h.session.GetSnapshot().Service.Runtime != runtimeUnavailable {
			t.Fatal("a new runtime started while the old one was not proven closed")
		}
		h.factory.set(func(f *fakeFactory) { f.closeErr = nil })
		if _, err := h.session.RetryRuntime(h.req()); err != nil {
			t.Fatal(err)
		}
		h.settle()
		if len(h.factory.callsNamed("close")) != 2 || len(h.factory.callsNamed("build:disabled")) != 1 {
			t.Fatalf("calls = %v, want the close retried before the rebuild", h.factory.callNames())
		}
	})
}

func TestRevertedLoggingStillRetriesTheFailedClose(t *testing.T) {
	h := newHarness(t)
	h.chooseLogging(installation.LoggingEnabled)
	id := h.create("hermes", localApp(1))
	old := h.factory.runtime()
	h.factory.set(func(f *fakeFactory) { f.closeErr = errors.New("still running") })
	h.chooseLogging(installation.LoggingDisabled)
	// Reverting the choice must not hand the half-closed runtime back.
	h.chooseLogging(installation.LoggingEnabled)
	if got := h.session.GetSnapshot().Service.Runtime; got != runtimeUnavailable {
		t.Fatalf("runtime after a failed close and a reverted choice = %q", got)
	}
	h.factory.set(func(f *fakeFactory) { f.closeErr = nil })
	if _, err := h.session.RetryRuntime(h.req()); err != nil {
		t.Fatal(err)
	}
	h.settle()
	if n := len(h.factory.callsNamed("close")); n != 2 {
		t.Fatalf("close calls = %d, want the failed close retried", n)
	}
	rt := h.factory.runtime()
	if rt == old || rt.logging != installation.LoggingEnabled || h.session.GetSnapshot().Service.Runtime != runtimeRunning {
		t.Fatal("no fresh runtime replaced the closed one")
	}
	if last := rt.lastReconcile(); len(last) != 1 || last[0].ID != id {
		t.Fatalf("new runtime reconciled %+v", last)
	}
}

func TestRealRuntimeFactorySetsLoggingKnobBeforeNewRuntime(t *testing.T) {
	original := newPortalRuntime
	defer func() { newPortalRuntime = original }()
	t.Setenv(noLogsKnob, "")
	var seen []string
	newPortalRuntime = func(string) Runtime {
		value, set := os.LookupEnv(noLogsKnob)
		if !set {
			value = "<unset>"
		}
		seen = append(seen, value)
		return nil
	}
	for _, logging := range []installation.Logging{installation.LoggingDisabled, installation.LoggingEnabled} {
		if _, err := RealRuntimeFactory(t.TempDir(), logging); err != nil {
			t.Fatal(err)
		}
	}
	if !slices.Equal(seen, []string{"true", "<unset>"}) {
		t.Fatalf("knob at NewRuntime = %v", seen)
	}
	if _, err := RealRuntimeFactory(t.TempDir(), installation.LoggingUndecided); err == nil {
		t.Fatal("the real factory started a runtime without a logging choice")
	}
}

// rejectAfterBinding binds the installation to tailnet-a through keep, then
// reports rejected online in tailnet-b under a collision-resolved name.
func rejectAfterBinding(h *harness, keep, rejected string) {
	rt := h.factory.runtime()
	rt.emitStatus(keep, online("keep", "one.ts.net", "tailnet-a"))
	rt.emitStatus(rejected, online("rejected-1", "two.ts.net", "tailnet-b"))
	h.settle()
}

func assertRejectionAlert(t *testing.T, h *harness) {
	t.Helper()
	alerts := h.disk().Installation.Alerts
	if len(alerts) != 1 || alerts[0].AssignedName == nil || *alerts[0].AssignedName != "rejected-1" ||
		alerts[0].RejectedMagicDNSSuffix == nil || *alerts[0].RejectedMagicDNSSuffix != "two.ts.net" {
		t.Fatalf("alert after recovery = %+v, want the rejected node's name and tailnet", alerts)
	}
	if len(h.disk().Rejections) != 0 {
		t.Fatal("rejection evidence outlived its cleanup")
	}
}

func TestRejectionEvidenceSurvivesRestartAfterCleanupFailure(t *testing.T) {
	h := newHarness(t)
	h.chooseLogging(installation.LoggingEnabled)
	keep := h.create("keep", localApp(1))
	rejected := h.create("rejected", localApp(2))
	h.factory.set(func(f *fakeFactory) { f.removeErr = errors.New("cleanup failed") })
	rejectAfterBinding(h, keep, rejected)
	if r := h.disk().Rejections; len(r) != 1 || r[0].PortalID != rejected || r[0].AssignedName != "rejected-1" {
		t.Fatalf("persisted evidence = %+v", r)
	}
	h.factory.set(func(f *fakeFactory) { f.removeErr = nil })
	h.restart()
	assertRejectionAlert(t, h)
}

func TestRejectionEvidenceSurvivesRestartBeforeCleanupFinishes(t *testing.T) {
	var failFinish atomic.Bool
	h := newHarness(t, func(h *harness) {
		h.storeOpt = Options{Hook: func(p Phase) error {
			if failFinish.Load() && p == PhaseCommitRename {
				return errors.New("crash before the cleanup's final save")
			}
			return nil
		}}
	})
	h.chooseLogging(installation.LoggingEnabled)
	keep := h.create("keep", localApp(1))
	rejected := h.create("rejected", localApp(2))
	// The identity cleanup succeeds, but the commit that finishes it does not.
	h.factory.set(func(f *fakeFactory) { f.onRemove = func() { failFinish.Store(true) } })
	rejectAfterBinding(h, keep, rejected)
	if p := h.portal(rejected); p == nil || p.Lifecycle != installation.LifecyclePendingTailnetRejection {
		t.Fatalf("rejected Portal before restart = %+v", p)
	}
	failFinish.Store(false)
	h.factory.set(func(f *fakeFactory) { f.onRemove = nil })
	h.restart()
	assertRejectionAlert(t, h)
}

// saveFailureHarness rejects one Portal whose cleanup succeeds, after which
// saves fail at phase while failSave is set.
type saveFailureHarness struct {
	*harness
	failSave       atomic.Bool
	saves          atomic.Int64 // failed save attempts
	keep, rejected string
}

func newSaveFailureHarness(t *testing.T, phase Phase, retryEvery time.Duration) *saveFailureHarness {
	t.Helper()
	interval := cleanupRetryInterval
	t.Cleanup(func() { cleanupRetryInterval = interval })
	cleanupRetryInterval = retryEvery
	f := &saveFailureHarness{}
	f.harness = newHarness(t, func(h *harness) {
		h.storeOpt = Options{Hook: func(p Phase) error {
			if f.failSave.Load() && p == phase {
				f.saves.Add(1)
				return errors.New("disk full")
			}
			return nil
		}}
	})
	f.chooseLogging(installation.LoggingEnabled)
	f.keep = f.create("keep", localApp(1))
	f.rejected = f.create("rejected", localApp(2))
	f.factory.set(func(ff *fakeFactory) { ff.onRemove = func() { f.failSave.Store(true) } })
	return f
}

func (f *saveFailureHarness) cleanups() int {
	return len(f.factory.callsNamed("remove:" + f.rejected))
}

// assertNothingRetries waits a few retry intervals and expects no publication,
// which every save retry makes.
func (f *saveFailureHarness) assertNothingRetries() {
	f.t.Helper()
	f.settle()
	f.engine.syncReachability()
	before := f.session.GetSnapshot().Sequence
	time.Sleep(5 * cleanupRetryInterval)
	if after := f.session.GetSnapshot().Sequence; after != before {
		f.t.Fatalf("published %d snapshots while nothing should retry", after-before)
	}
	if p := f.portal(f.rejected); p == nil || p.Lifecycle != installation.LifecyclePendingTailnetRejection {
		f.t.Fatalf("rejected Portal = %+v, want still pending", p)
	}
	if n := f.cleanups(); n != 1 {
		f.t.Fatalf("cleanup calls = %d, want 1", n)
	}
}

func TestRejectionRemoveRetriesOnlyTheSave(t *testing.T) {
	f := newSaveFailureHarness(t, PhaseCommitWrite, 10*time.Millisecond)
	rejectAfterBinding(f.harness, f.keep, f.rejected)

	// Every snapshot while the save keeps failing reports the problem.
	var unreported atomic.Bool
	f.session.Subscribe(func(s Snapshot) {
		for _, p := range s.Portals {
			if f.failSave.Load() && p.ID == f.rejected && p.Problem != ProblemCleanupFailed {
				unreported.Store(true)
			}
		}
	})
	waitFor(t, "repeated save attempts", func() bool { return f.saves.Load() >= 3 })
	if unreported.Load() {
		t.Fatal("a snapshot between attempts dropped the cleanup problem")
	}
	if alerts := f.disk().Installation.Alerts; len(alerts) != 0 {
		t.Fatalf("alerts while saving fails = %+v", alerts)
	}

	// Saving works again; no restart and no new mutation.
	f.failSave.Store(false)
	waitFor(t, "cleanup to finish", func() bool { return f.portal(f.rejected) == nil })
	f.settle()
	assertRejectionAlert(t, f.harness)
	if n := f.cleanups(); n != 1 {
		t.Fatalf("cleanup calls = %d, want 1", n)
	}
}

func TestWaitingRejectionSaveLeavesTheRuntimeAlone(t *testing.T) {
	f := newSaveFailureHarness(t, PhaseCommitWrite, 10*time.Millisecond)
	broken := f.create("broken", localApp(3))
	f.factory.set(func(ff *fakeFactory) { ff.outcomes[broken] = portal.OutcomeStartFailed })
	rejectAfterBinding(f.harness, f.keep, f.rejected)

	reconciles := len(f.factory.callsNamed("reconcile"))
	waitFor(t, "repeated save attempts", func() bool { return f.saves.Load() >= 3 })
	if n := len(f.factory.callsNamed("reconcile")); n != reconciles {
		t.Fatalf("save retries reconciled %d more times", n-reconciles)
	}
}

func TestMutationWhileRejectionSaveWaitsDoesNotRepeatCleanup(t *testing.T) {
	f := newSaveFailureHarness(t, PhaseCommitWrite, time.Hour)
	rejectAfterBinding(f.harness, f.keep, f.rejected)
	f.factory.set(func(ff *fakeFactory) {
		ff.onRemove = nil
		ff.outcomes[f.rejected] = portal.OutcomeCloseFailed
	})
	f.failSave.Store(false)
	f.create("another", localApp(3))
	if n := f.cleanups(); n != 1 {
		t.Fatalf("cleanup calls after a mutation = %d, want 1", n)
	}
	if p := f.portal(f.rejected); p == nil || p.Problem != ProblemCleanupFailed {
		t.Fatalf("waiting Portal after a mutation = %+v", p)
	}
}

func TestNoRejectionRetryAfterSaveFailsAtRename(t *testing.T) {
	f := newSaveFailureHarness(t, PhaseCommitRename, 10*time.Millisecond)
	rejectAfterBinding(f.harness, f.keep, f.rejected)
	f.assertNothingRetries()
}

func TestNoRejectionRetryAfterRuntimeCleanupFails(t *testing.T) {
	f := newSaveFailureHarness(t, PhaseCommitWrite, 10*time.Millisecond)
	f.factory.set(func(ff *fakeFactory) { ff.onRemove, ff.removeErr = nil, errors.New("cleanup failed") })
	rejectAfterBinding(f.harness, f.keep, f.rejected)
	f.assertNothingRetries()
}

func TestWaitingRejectionSaveDoesNotCommitAfterClose(t *testing.T) {
	f := newSaveFailureHarness(t, PhaseCommitWrite, time.Hour)
	rejectAfterBinding(f.harness, f.keep, f.rejected)
	f.failSave.Store(false)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := f.engine.Close(ctx); err != nil {
		t.Fatal(err)
	}
	// The retry the timer would make, run after the worker has exited.
	f.engine.finishRejection(f.rejected, map[string]bool{f.rejected: true})
	if disk := f.disk(); len(disk.Installation.Alerts) != 0 || len(disk.Rejections) != 1 {
		t.Fatalf("committed after Close: alerts %+v, rejections %+v", disk.Installation.Alerts, disk.Rejections)
	}
}

func TestInvalidRejectionEvidenceFailsClosed(t *testing.T) {
	const pendingID, activeID = "9f55ca93-d7b3-4eab-a871-310ea576005a", "5ea74329-3144-4ba2-925f-138d14d61fcc"
	base := func() State {
		in := installation.New()
		in.Logging = installation.LoggingEnabled
		in.Binding = &installation.TailnetBinding{Name: "tailnet-a", MagicDNSSuffix: "one.ts.net"}
		for _, p := range []struct {
			id        string
			lifecycle installation.Lifecycle
		}{{pendingID, installation.LifecyclePendingTailnetRejection}, {activeID, installation.LifecycleActive}} {
			in.Portals = append(in.Portals, installation.Portal{ID: p.id, Name: "hermes", Destination: localApp(1), PublicAccess: portal.PublicAccessModePrivate, CreatedAt: testStart, DesiredState: portal.DesiredStateEnabled, Lifecycle: p.lifecycle})
		}
		return State{Schema: stateSchema, Installation: in}
	}
	valid := base()
	valid.Rejections = []Rejection{{PortalID: pendingID, AssignedName: "hermes-1", RejectedMagicDNSSuffix: "two.ts.net"}}
	if _, err := encodeState(valid); err != nil {
		t.Fatalf("valid evidence refused: %v", err)
	}
	for _, tc := range []struct {
		name string
		r    []Rejection
	}{
		{"unknown Portal", []Rejection{{PortalID: "0f55ca93-d7b3-4eab-a871-310ea576005a"}}},
		{"active Portal", []Rejection{{PortalID: activeID}}},
		{"unsafe name", []Rejection{{PortalID: pendingID, AssignedName: "Not A Label"}}},
		{"unsafe suffix", []Rejection{{PortalID: pendingID, RejectedMagicDNSSuffix: "evil.example"}}},
		{"duplicate", []Rejection{{PortalID: pendingID}, {PortalID: pendingID}}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			st := base()
			st.Rejections = tc.r
			if _, err := encodeState(st); err == nil {
				t.Fatal("invalid rejection evidence was written")
			}
			data, err := json.Marshal(st)
			if err != nil {
				t.Fatal(err)
			}
			if _, err := decodeState(data); !errors.Is(err, ErrUnsupportedState) {
				t.Fatalf("decodeState() = %v, want unsupportedState", err)
			}
		})
	}
}

// rejectMigrated rejects hermes, whose identity has original, checkpoint and
// working copies, and keeps the other Portal.
func rejectMigrated(t *testing.T, h *harness) {
	t.Helper()
	h.settle()
	if n := len(identityPaths(t, h.dir)); n != 3 {
		t.Fatalf("copies before rejection = %d, want original, checkpoint and working", n)
	}
	rejectAfterBinding(h, otherID, hermesID)
}

func TestRejectingAMigratedPortalDeletesEveryCopy(t *testing.T) {
	h := migratedHarness(t)
	before := untouched(t, h.dir)
	rejectMigrated(t, h)
	assertRemoved(t, h, hermesID)
	assertRejectionAlert(t, h)
	if after := untouched(t, h.dir); !reflect.DeepEqual(after, before) {
		t.Fatalf("other files changed: %v -> %v", before, after)
	}
}

func TestRejectionFinishesAfterTheFinalSaveFails(t *testing.T) {
	interval := cleanupRetryInterval
	t.Cleanup(func() { cleanupRetryInterval = interval })
	cleanupRetryInterval = 10 * time.Millisecond
	var failSave atomic.Bool
	h := migratedHarness(t)
	h.storeOpt.Hook = func(p Phase) error {
		if failSave.Load() && p == PhaseCommitWrite {
			return errors.New("disk full")
		}
		return nil
	}
	h.restart()
	h.factory.set(func(f *fakeFactory) {
		remove := f.onRemove
		f.onRemove = func() { remove(); failSave.Store(true) }
	})
	before := untouched(t, h.dir)
	rejectMigrated(t, h)
	if p := h.portal(hermesID); p == nil || p.Problem != ProblemCleanupFailed {
		t.Fatalf("rejected Portal while saving fails = %+v", p)
	}
	if found := identityPaths(t, h.dir); len(found) != 0 {
		t.Fatalf("identity left at %v", found)
	}
	failSave.Store(false)
	waitFor(t, "cleanup to finish", func() bool { return h.portal(hermesID) == nil })
	h.settle()
	assertRemoved(t, h, hermesID)
	assertRejectionAlert(t, h)
	if after := untouched(t, h.dir); !reflect.DeepEqual(after, before) {
		t.Fatalf("other files changed: %v -> %v", before, after)
	}
}

func TestRejectionFinishesAfterACopyDeletionFailsAndRestart(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root bypasses file permissions")
	}
	h := migratedHarness(t)
	originals := filepath.Join(h.dir, identitiesDir)
	if err := os.Chmod(originals, 0o500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(originals, 0o700) })
	before := untouched(t, h.dir)
	rejectMigrated(t, h)
	if p := h.portal(hermesID); p == nil || p.Lifecycle != installation.LifecyclePendingTailnetRejection || p.Problem != ProblemCleanupFailed {
		t.Fatalf("rejected Portal after a failed deletion = %+v", p)
	}
	if found := identityPaths(t, h.dir); len(found) != 1 || found[0] != filepath.Join("tsnet", hermesOriginal) {
		t.Fatalf("copies after the failure = %v", found)
	}
	if err := os.Chmod(originals, 0o700); err != nil {
		t.Fatal(err)
	}
	h.restart()
	h.settle()
	assertRemoved(t, h, hermesID)
	assertRejectionAlert(t, h)
	after := untouched(t, h.dir)
	// Only the mode this test changed differs.
	delete(before, identitiesDir)
	delete(after, identitiesDir)
	if !reflect.DeepEqual(after, before) {
		t.Fatalf("other files changed: %v -> %v", before, after)
	}
}

func TestImportedPendingRejectionIsCleanedUpWithoutEvidence(t *testing.T) {
	h := newHarness(t, func(h *harness) {
		write(t, filepath.Join(h.dir, "installation-v3.json"), fixture(t, "v3.json"), 0o600)
	})
	h.settle()
	if n := len(h.factory.callsNamed("remove:" + hermesID)); n != 1 {
		t.Fatalf("cleanup calls for the imported rejection = %d", n)
	}
	disk := h.disk()
	if len(disk.Installation.Portals) != 0 || len(disk.Installation.Alerts) != 2 {
		t.Fatalf("after cleanup: portals %+v, alerts %+v", disk.Installation.Portals, disk.Installation.Alerts)
	}
	if a := disk.Installation.Alerts[1]; a.AssignedName != nil || a.RejectedMagicDNSSuffix != nil || a.ExpectedMagicDNSSuffix == nil {
		t.Fatalf("alert from evidence-less historical rejection = %+v", a)
	}
}
