package main

import (
	"context"
	"errors"
	"net"
	"slices"
	"strings"
	"testing"

	"github.com/chrisbanes/portico/helper/internal/discovery"
	"github.com/chrisbanes/portico/helper/internal/installation"
	"github.com/chrisbanes/portico/helper/internal/ipc"
	"github.com/chrisbanes/portico/helper/internal/management"
	"github.com/chrisbanes/portico/helper/internal/portal"
	"github.com/chrisbanes/portico/helper/internal/service"
)

const authURL = "https://login.tailscale.com/a/secret"

func connection(state portal.State) service.PortalSnapshot {
	p := web()
	p.Connection = &service.Connection{State: state, Freshness: "current"}
	if state == portal.StateAuthenticating {
		p.Availability = map[service.Operation]service.Availability{service.OpResumeEnrolment: {Available: true}}
	}
	return p
}

func urlEvent() service.EnrolmentEvent {
	return service.EnrolmentEvent{Kind: service.EnrolmentAuthenticationURL, PortalID: webID, URL: authURL}
}

// browse runs args, recording what would have been opened.
func browse(ctx context.Context, f *fake, openErr error, args ...string) (outcome, []string) {
	var stdout, stderr strings.Builder
	var opened []string
	code := run(ctx, args, env{
		dial:   func(context.Context, ipc.Variant, string) (client, error) { return f, nil },
		stdout: &stdout, stderr: &stderr,
		openURL: func(u string) error {
			opened = append(opened, u)
			return openErr
		},
	})
	return outcome{code, stdout.String(), stderr.String()}, opened
}

func TestEnrolUsage(t *testing.T) {
	for _, args := range []string{
		"create web", "create web localhost", "create web 3000 --no-browser", "login", "login web --yes",
		"logging maybe", "logging --wait", "discover --wait", "discover web", "list --no-browser",
	} {
		f := standard()
		if got := cli(f, strings.Fields(args)...); got.code != exitUsage || len(f.calls) != 0 {
			t.Errorf("%s: exit %d, calls %v", args, got.code, f.methods())
		}
	}
}

func TestLogging(t *testing.T) {
	s := snapshot(7)
	s.Logging = installation.LoggingUndecided
	f := &fake{snap: s}
	if got := cli(f, "logging"); got.stdout != "undecided\n" || len(f.calls) != 1 {
		t.Errorf("show: %+v %v", got, f.methods())
	}
	if got := cli(f, "logging", "--json"); got.stdout != `{"version":1,"command":"logging","logging":"undecided"}`+"\n" {
		t.Errorf("show JSON: %+v", got)
	}
	got := cli(f, "logging", "enabled")
	last := f.calls[len(f.calls)-1]
	if got.code != exitOK || got.stdout != "Accepted: logging enabled\n" || last.method != "setOperationalLogging" ||
		last.params != (service.SetOperationalLoggingParams{Logging: installation.LoggingEnabled}) || last.mutation.ExpectedRevision != 7 {
		t.Errorf("set: %+v %+v", got, last)
	}
}

func TestDiscover(t *testing.T) {
	f := &fake{snap: snapshot(1), candidates: []discovery.Candidate{{LocalAppPort: 3000, ProcessLabel: "node", SuggestedPortalName: "api"}}}
	if got := cli(f, "discover"); got.code != exitOK || !strings.Contains(got.stdout, "SUGGESTED NAME") || !strings.Contains(got.stdout, "api") {
		t.Errorf("%+v", got)
	}
	want := `{"version":1,"command":"discover","candidates":[{"localAppPort":3000,"processLabel":"node","suggestedPortalName":"api"}]}` + "\n"
	if got := cli(f, "discover", "--json"); got.stdout != want {
		t.Errorf("JSON: %+v", got)
	}
	f.candidates = nil
	if got := cli(f, "discover", "--json"); got.stdout != `{"version":1,"command":"discover","candidates":[]}`+"\n" {
		t.Errorf("empty JSON: %+v", got)
	}
	f.reply = func(call) (any, error) { return nil, &management.Error{Code: "capabilityUnavailable"} }
	if got := cli(f, "discover"); got.code != exitService || !strings.Contains(got.stderr, "portico create <name> <port>") {
		t.Errorf("unavailable: %+v", got)
	}
}

func TestCreate(t *testing.T) {
	for _, tc := range []struct {
		destination string
		want        portal.Destination
	}{
		{"3000", portal.Destination{Kind: portal.DestinationLocalApp, Port: 3000}},
		{"https://box.lan:8443", portal.Destination{Kind: portal.DestinationRemoteApp, Scheme: "https", Host: "box.lan", Port: 8443}},
	} {
		f := standard()
		got := cli(f, "create", "web", tc.destination)
		last := f.calls[len(f.calls)-1]
		params := service.CreatePortalParams{Name: "web", Destination: tc.want, PublicAccess: portal.PublicAccessModePrivate}
		if got.code != exitOK || last.method != "createPortal" || last.params != params || !strings.Contains(got.stdout, "portico login "+webID) {
			t.Errorf("%s: %+v %+v", tc.destination, got, last)
		}
	}
	for _, tc := range []struct {
		err    error
		code   int
		stderr string
	}{
		{&management.Error{Code: "loggingChoiceRequired"}, exitService, "portico logging enabled"},
		{management.ErrUncertain, exitUncertain, "second Portal"},
	} {
		f := standard()
		f.reply = func(call) (any, error) { return nil, tc.err }
		if got := cli(f, "create", "web", "3000"); got.code != tc.code || !strings.Contains(got.stderr, tc.stderr) {
			t.Errorf("%v: %+v", tc.err, got)
		}
	}
}

func TestLogin(t *testing.T) {
	authenticating := snapshot(8, connection(portal.StateAuthenticating))
	script := []any{authenticating, urlEvent(), snapshot(8, connection(portal.StateOnline))}
	for _, tc := range []struct {
		args, stdout, stderr string
		opened               bool
	}{
		{"login web", authURL + "\n", "", true},
		{"login web --no-browser", authURL + "\n", "", false},
		{"login web --json", `"authenticationURL":"` + authURL + `"`, "", true},
		{"login web --wait", "Online.\n", "sign in at " + authURL, true},
		{"login web --wait --json", `"wait":{"satisfied":true}`, "sign in at " + authURL, true},
		{"create web 3000 --wait", "Done.\n", "sign in at " + authURL, true},
		{"create web 3000 --wait --no-browser --json", `"wait":{"satisfied":true}`, "sign in at " + authURL, false},
	} {
		f := standard()
		f.script = script
		got, opened := browse(context.Background(), f, nil, strings.Fields(tc.args)...)
		if got.code != exitOK || !strings.Contains(got.stdout, tc.stdout) || (len(opened) == 1) != tc.opened ||
			(tc.stderr == "" && got.stderr != "") || !strings.Contains(got.stderr, tc.stderr) {
			t.Errorf("%s: %+v %v", tc.args, got, opened)
		}
		// Exactly one place gets the URL.
		if n := strings.Count(got.stdout+got.stderr, authURL); n != 1 {
			t.Errorf("%s: URL appears %d times: %+v", tc.args, n, got)
		}
		if strings.Contains(tc.args, "--wait") && strings.Contains(got.stdout, authURL) {
			t.Errorf("%s: URL on stdout: %s", tc.args, got.stdout)
		}
	}
	f := standard()
	f.script = script
	got, _ := browse(context.Background(), f, errors.New("no "+authURL), "login", "web")
	if got.code != exitOK || got.stderr != "portico: could not open a browser\n" {
		t.Errorf("open failure: %+v", got)
	}
}

func TestLoginAlreadyOnline(t *testing.T) {
	f := standard()
	f.script = []any{snapshot(7, connection(portal.StateOnline))}
	got, opened := browse(context.Background(), f, nil, "login", "web")
	if got.code != exitOK || got.stdout != "Online.\n" || len(opened) != 0 || slices.Contains(f.methods(), "resumeEnrolment") {
		t.Errorf("%+v %v", got, f.methods())
	}
}

func TestLoginStops(t *testing.T) {
	authenticating := snapshot(8, connection(portal.StateAuthenticating))
	stopped, removing, rejected, startFailed := connection(portal.StateOnline), web(), web(), web()
	stopped.DesiredState = portal.DesiredStateStopped
	removing.Lifecycle = installation.LifecyclePendingRemoval
	rejected.Lifecycle = installation.LifecyclePendingTailnetRejection
	startFailed.Problem = service.ProblemStartFailed
	unavailable, unchosen := snapshot(8, web()), snapshot(8, web())
	unavailable.Portals[0].Connection = nil
	unavailable.Service.Runtime = "unavailable"
	unchosen.Portals[0].Connection = nil
	unchosen.Service.Runtime = "loggingChoiceRequired"
	event := func(kind service.EnrolmentEventKind) service.EnrolmentEvent {
		return service.EnrolmentEvent{Kind: kind, PortalID: webID}
	}
	stale := urlEvent()
	stale.RequestID = "another"

	for _, tc := range []struct {
		script []any
		reason string
	}{
		{[]any{snapshot(8, rejected)}, "pendingTailnetRejection"},
		{[]any{snapshot(8, removing)}, "pendingRemoval"},
		{[]any{snapshot(8)}, "portalRemoved"},
		{[]any{snapshot(8, stopped)}, "superseded"},
		{[]any{snapshot(8, startFailed)}, "startFailed"},
		{[]any{snapshot(8, connection(portal.StateError))}, "error"},
		{[]any{snapshot(8, connection(portal.StateAwaitingApproval))}, "awaitingApproval"},
		{[]any{unavailable}, "unavailable"},
		{[]any{unchosen}, "loggingChoiceRequired"},
		{[]any{authenticating, event(service.EnrolmentCancelled)}, "superseded"},
		{[]any{authenticating, event(service.EnrolmentFailed)}, "loginFailed"},
		{[]any{authenticating, stale}, "disconnected"},
		{[]any{snapshot(8, connection(portal.StateConnecting))}, "disconnected"},
	} {
		f := standard()
		f.script = tc.script
		got, opened := browse(context.Background(), f, nil, "login", "web", "--json")
		if got.code != exitUnsatisfied || !strings.Contains(got.stdout, `"reason":"`+tc.reason+`"`) || len(opened) != 0 || strings.Contains(got.stdout+got.stderr, authURL) {
			t.Errorf("%s: %+v %v", tc.reason, got, opened)
		}
	}
}

// The cancelled event can arrive before the snapshot that explains it.
func TestLoginCancelledNamesTheCause(t *testing.T) {
	rejected, removing := web(), web()
	rejected.Lifecycle = installation.LifecyclePendingTailnetRejection
	removing.Lifecycle = installation.LifecyclePendingRemoval
	for _, tc := range []struct {
		now    service.Snapshot // what getSnapshot says once cancelled
		reason string
	}{
		{snapshot(9, rejected), "pendingTailnetRejection"},
		{snapshot(9, removing), "pendingRemoval"},
		{snapshot(9), "portalRemoved"},
		{snapshot(9, connection(portal.StateAuthenticating)), "superseded"},
	} {
		f := standard()
		f.script = []any{snapshot(8, connection(portal.StateAuthenticating)), service.EnrolmentEvent{Kind: service.EnrolmentCancelled, PortalID: webID}}
		f.hang = true
		f.reply = func(call) (any, error) {
			f.snap = tc.now
			return management.Receipt{RequestID: "r"}, nil
		}
		got, _ := browse(context.Background(), f, nil, "login", "web", "--json")
		if got.code != exitUnsatisfied || !strings.Contains(got.stdout, `"reason":"`+tc.reason+`"`) {
			t.Errorf("%s: %+v", tc.reason, got)
		}
	}
}

// A resume cut off before it was sent is not a refusal.
func TestResumeEnrolmentCutOff(t *testing.T) {
	for _, detach := range []bool{true, false} {
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		f := standard()
		f.script, f.hang = []any{snapshot(8, connection(portal.StateAuthenticating))}, true
		f.reply = func(call) (any, error) {
			if detach {
				cancel()
				return nil, context.Canceled
			}
			return nil, net.ErrClosed
		}
		code, reason := exitUnsatisfied, "disconnected"
		if detach {
			code, reason = exitInterrupted, reasonDetached
		}
		got, _ := browse(ctx, f, nil, "login", "web", "--json")
		if got.code != code || !strings.Contains(got.stdout, `"reason":"`+reason+`"`) {
			t.Errorf("%s: %+v", reason, got)
		}
	}
}

func TestResumeEnrolment(t *testing.T) {
	authenticating := func(revision uint64) service.Snapshot {
		return snapshot(revision, connection(portal.StateAuthenticating))
	}
	resumes := func(f *fake) (revisions []uint64) {
		for _, c := range f.calls {
			if c.method == "resumeEnrolment" {
				revisions = append(revisions, c.mutation.ExpectedRevision)
			}
		}
		return revisions
	}
	// A refusal because state moved is decided again on the next snapshot;
	// once accepted, later snapshots send nothing.
	for _, code := range []ipc.Code{"revisionConflict", "notAvailable"} {
		f := standard()
		f.script = []any{authenticating(8), authenticating(9), authenticating(9), urlEvent()}
		refused := false
		f.reply = func(call) (any, error) {
			if !refused {
				refused = true
				return nil, &management.Error{Code: code}
			}
			return management.Receipt{RequestID: "r"}, nil
		}
		got, _ := browse(context.Background(), f, nil, "login", "web")
		if got.code != exitOK || !slices.Equal(resumes(f), []uint64{8, 9}) {
			t.Errorf("%s: %+v %v", code, got, resumes(f))
		}
	}
	for _, tc := range []struct {
		err    error
		reason string
	}{
		{management.ErrUncertain, "disconnected"},
		{&management.Error{Code: "runtimeUnavailable"}, "runtimeUnavailable"},
	} {
		f := standard()
		f.script, f.hang = []any{authenticating(8)}, true
		f.reply = func(call) (any, error) { return nil, tc.err }
		got, _ := browse(context.Background(), f, nil, "login", "web", "--json")
		if got.code != exitUnsatisfied || !strings.Contains(got.stdout, `"reason":"`+tc.reason+`"`) {
			t.Errorf("%s: %+v", tc.reason, got)
		}
	}
}

func TestLoginDetach(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	f := standard()
	f.script, f.hang, f.onDrained = []any{snapshot(8, connection(portal.StateConnecting))}, true, cancel
	got, _ := browse(ctx, f, nil, "create", "web", "3000", "--wait")
	if got.code != exitInterrupted || !strings.Contains(got.stderr, "stays accepted") || slices.Contains(f.methods(), "removePortal") {
		t.Errorf("%+v %v", got, f.methods())
	}
}

func TestOpener(t *testing.T) {
	for _, tc := range []struct {
		goos, set, want string
	}{
		{"darwin", "", "open"},
		{"darwin", "SSH_CONNECTION", ""},
		{"linux", "", ""},
		{"linux", "DISPLAY", "xdg-open"},
		{"linux", "WAYLAND_DISPLAY", "xdg-open"},
		{"freebsd", "DISPLAY", ""},
	} {
		got := opener(tc.goos, func(name string) string {
			if name == tc.set {
				return "1"
			}
			return ""
		})
		if got != tc.want {
			t.Errorf("%s %s: %q", tc.goos, tc.set, got)
		}
	}
}
