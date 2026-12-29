package main

import (
	"bytes"
	"context"
	"encoding/json"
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

const (
	webID  = "11111111-1111-4111-8111-111111111111"
	dupID  = "22222222-2222-4222-8222-222222222222"
	dup2ID = "33333333-3333-4333-8333-333333333333"
)

type call struct {
	method   string
	mutation *management.Mutation
	params   any
}

// fake is a management service: it serves snap, records every call and
// answers mutations with reply.
type fake struct {
	snap      service.Snapshot
	reply     func(call) (any, error) // nil accepts every mutation
	report    string
	updates   []service.Snapshot // streamed after subscribe
	hang      bool               // keep the stream open after updates
	onDrained func()
	calls     []call
	stream    chan service.Snapshot

	// script, after subscribe, streams snapshots and enrolment events in
	// order. An event waits for resumeEnrolment and takes its request ID.
	script     []any
	events     chan service.EnrolmentEvent
	resumed    chan string
	candidates []discovery.Candidate
}

func (f *fake) Call(_ context.Context, method string, m *management.Mutation, params, result any) error {
	c := call{method, m, params}
	f.calls = append(f.calls, c)
	var value any
	switch method {
	case "getSnapshot":
		value = f.snap
	case "discoverLocalApps":
		if f.reply != nil {
			_, err := f.reply(c)
			return err
		}
		value = management.DiscoverResult{Candidates: f.candidates}
	case "getDiagnostics":
		value = management.DiagnosticsResult{Report: f.report}
	case "subscribe":
		if f.script != nil {
			f.play()
			return nil
		}
		f.stream = make(chan service.Snapshot, len(f.updates))
		for _, s := range f.updates {
			f.stream <- s
		}
		if !f.hang {
			close(f.stream)
		} else if f.onDrained != nil {
			f.onDrained()
		}
	default:
		value = management.Receipt{RequestID: "r", AcceptedRevision: 8, Outcome: service.OutcomeAccepted}
		if method == "createPortal" {
			value = management.Receipt{RequestID: "r", AcceptedRevision: 8, PortalID: webID, Outcome: service.OutcomeAccepted}
		}
		if f.reply != nil {
			v, err := f.reply(c)
			if err != nil {
				return err
			}
			value = v
		}
		if method == "resumeEnrolment" && f.resumed != nil {
			f.resumed <- m.RequestID
		}
	}
	if result == nil {
		return nil
	}
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	return json.Unmarshal(data, result)
}

// play streams the script over unbuffered channels, so it arrives in order.
func (f *fake) play() {
	stream, events := make(chan service.Snapshot), make(chan service.EnrolmentEvent)
	f.stream, f.events, f.resumed = stream, events, make(chan string, 8)
	script, resumed := f.script, f.resumed
	go func() {
		var requestID string
		for _, step := range script {
			switch step := step.(type) {
			case service.Snapshot:
				stream <- step
			case service.EnrolmentEvent:
				if requestID == "" {
					requestID = <-resumed
				}
				if step.RequestID == "" {
					step.RequestID = requestID
				}
				events <- step
			}
		}
		if f.hang {
			if f.onDrained != nil {
				f.onDrained()
			}
			return
		}
		close(stream)
	}()
}

func (f *fake) Snapshots() <-chan service.Snapshot       { return f.stream }
func (f *fake) Enrolment() <-chan service.EnrolmentEvent { return f.events }
func (f *fake) Close() error                             { return nil }

func (f *fake) methods() []string {
	var names []string
	for _, c := range f.calls {
		names = append(names, c.method)
	}
	return names
}

func web() service.PortalSnapshot {
	return service.PortalSnapshot{
		ID: webID, Name: "web",
		Destination:  portal.Destination{Kind: portal.DestinationLocalApp, Port: 3000},
		PublicAccess: portal.PublicAccessModePrivate,
		DesiredState: portal.DesiredStateEnabled,
		Lifecycle:    installation.LifecycleActive,
		Connection:   &service.Connection{State: portal.StateOnline, PortalURL: "https://web.example.ts.net", Freshness: "current"},
	}
}

func snapshot(revision uint64, portals ...service.PortalSnapshot) service.Snapshot {
	return service.Snapshot{Revision: revision, Service: service.ServiceState{Runtime: "running"}, Portals: portals}
}

func standard() *fake {
	dup, dup2 := web(), web()
	dup.ID, dup.Name = dupID, "dup"
	dup2.ID, dup2.Name = dup2ID, "dup"
	return &fake{snap: snapshot(7, web(), dup, dup2)}
}

type outcome struct {
	code           int
	stdout, stderr string
}

func invoke(ctx context.Context, f *fake, stdin string, terminal bool, args ...string) outcome {
	var stdout, stderr bytes.Buffer
	code := run(ctx, args, env{
		dial:     func(context.Context, ipc.Variant, string) (client, error) { return f, nil },
		stdin:    strings.NewReader(stdin),
		terminal: terminal,
		stdout:   &stdout,
		stderr:   &stderr,
	})
	return outcome{code, stdout.String(), stderr.String()}
}

func cli(f *fake, args ...string) outcome {
	return invoke(context.Background(), f, "", false, args...)
}

func TestUsage(t *testing.T) {
	for _, args := range [][]string{
		{}, {"nope"}, {"status"}, {"list", "web"}, {"list", "--wait"}, {"stop", "web", "--yes"},
		{"make-public"}, {"make-private", "web", "--yes"}, {"retry-public", "web", "--yes"}, {"make-public", "web", "8443"},
		{"list", "--variant", "staging"}, {"list", "--variant", "test"}, {"list", "--variant", "test", "--runtime-dir", "rel"},
		{"list", "--runtime-dir", "/tmp"}, {"list", "--nope"},
		{"edit", "web", "localhost"}, {"edit", "web", "70000"}, {"edit", "web", "ftp://h:1"},
		{"edit", "web", "http://host"}, {"edit", "web", "http://host:80/path"}, {"edit", "web", "http://u@host:80"},
		{"edit", "web", "http://host:80//"}, {"edit", "web", "http://host:80/path/"}, {"create", "web", "http://host:80/path"},
		{"edit", "web", "http://host:80/?q=1"}, {"edit", "web", "http://host:80/?"}, {"edit", "web", "http://host:80/#x"},
		{"edit", "web", "http://host:80/#"}, {"edit", "web", "http://host:80#/"}, {"edit", "web", "http://host/"},
	} {
		f := standard()
		if got := cli(f, args...); got.code != exitUsage || len(f.calls) != 0 {
			t.Errorf("%v: exit %d, calls %v", args, got.code, f.methods())
		}
	}
	if got := cli(standard(), "--help"); got.code != exitOK || got.stdout != usage {
		t.Errorf("--help: %+v", got)
	}
	want := `{"version":1,"command":"","error":{"code":"usage","retryable":false}}` + "\n"
	if got := cli(standard(), "--json", "--nope"); got.stdout != want {
		t.Errorf("JSON usage error: %q", got.stdout)
	}
}

func TestSelection(t *testing.T) {
	for _, tc := range []struct {
		selector string
		code     int
		stderr   string
	}{
		{webID, exitOK, ""},
		{"web", exitOK, ""},
		{"nope", exitPortal, `no Portal "nope"`},
		{"dup", exitPortal, dupID + ", " + dup2ID},
		{dupID, exitOK, ""},
	} {
		got := cli(standard(), "status", tc.selector)
		if got.code != tc.code || !strings.Contains(got.stderr, tc.stderr) {
			t.Errorf("%s: %+v", tc.selector, got)
		}
	}
	got := cli(standard(), "status", "dup", "--json")
	if !strings.Contains(got.stdout, `"code":"ambiguousPortal"`) || !strings.Contains(got.stdout, dup2ID) {
		t.Errorf("ambiguous JSON: %s", got.stdout)
	}
}

func TestOutput(t *testing.T) {
	f := &fake{snap: snapshot(7, web()), report: "report\n"}
	const portalJSON = `{"id":"` + webID + `","name":"web","destination":{"kind":"localApp","port":3000},"publicAccess":"private","desiredState":"enabled","lifecycle":"active",` +
		`"connection":{"state":"online","portalURL":"https://web.example.ts.net","freshness":"current"},"availability":null}`
	for _, tc := range []struct{ args, want string }{
		{"list --json", `{"version":1,"command":"list","portals":[` + portalJSON + `]}` + "\n"},
		{"status web --json", `{"version":1,"command":"status","portal":` + portalJSON + `}` + "\n"},
		{"url web --json", `{"version":1,"command":"url","portal":` + portalJSON + `,"url":"https://web.example.ts.net"}` + "\n"},
		{"url web", "https://web.example.ts.net\n"},
		{"diagnostics", "report\n"},
		{"diagnostics web --json", `{"version":1,"command":"diagnostics","report":"report\n"}` + "\n"},
		{"stop web --json", `{"version":1,"command":"stop","receipt":{"requestID":"r","acceptedAt":"0001-01-01T00:00:00Z","recoverUntil":"0001-01-01T00:00:00Z","acceptedRevision":8,"operation":"","outcome":"accepted"}}` + "\n"},
		{"stop web", "Accepted: stop web\n"},
	} {
		if got := cli(f, strings.Fields(tc.args)...); got.code != exitOK || got.stdout != tc.want || got.stderr != "" {
			t.Errorf("%s: %+v\nwant %q", tc.args, got, tc.want)
		}
	}
	for _, args := range []string{"list", "status web"} {
		if got := cli(f, strings.Fields(args)...); !strings.Contains(got.stdout, webID) || !strings.Contains(got.stdout, "127.0.0.1:3000") {
			t.Errorf("%s: %s", args, got.stdout)
		}
	}
	if got := cli(&fake{snap: snapshot(1)}, "list", "--json"); got.stdout != `{"version":1,"command":"list","portals":[]}`+"\n" {
		t.Errorf("empty list: %s", got.stdout)
	}
}

func TestURLStates(t *testing.T) {
	p := web()
	p.Connection.Freshness = "lastKnown"
	got := cli(&fake{snap: snapshot(1, p)}, "url", "web")
	if got.code != exitOK || got.stdout != "https://web.example.ts.net\n" || !strings.Contains(got.stderr, "last known") {
		t.Errorf("last known: %+v", got)
	}
	p.Connection = nil
	got = cli(&fake{snap: snapshot(1, p)}, "url", "web")
	if got.code != exitService || got.stdout != "" {
		t.Errorf("no URL: %+v", got)
	}
}

func TestStartupFailureIsNotAnEmptyList(t *testing.T) {
	s := snapshot(0)
	s.Service.StartupFailure = service.CodeUnsupportedState
	got := cli(&fake{snap: s}, "list", "--json")
	if got.code != exitService || got.stdout != `{"version":1,"command":"list","error":{"code":"unsupportedState","retryable":false}}`+"\n" {
		t.Errorf("%+v", got)
	}
}

func TestDialFailures(t *testing.T) {
	var stderr bytes.Buffer
	code := run(context.Background(), []string{"list"}, env{
		dial:   func(context.Context, ipc.Variant, string) (client, error) { return nil, ipc.ErrNotRunning },
		stdout: &stderr, stderr: &stderr,
	})
	if code != exitUnreachable || !strings.Contains(stderr.String(), "not running") {
		t.Errorf("exit %d: %s", code, stderr.String())
	}
}

func TestMutations(t *testing.T) {
	removing := web()
	removing.Lifecycle = installation.LifecyclePendingRemoval
	removing.Availability = map[service.Operation]service.Availability{service.OpRetryRemoval: {Available: true}}
	for _, tc := range []struct {
		args   string
		portal service.PortalSnapshot
		method string
		params any
	}{
		{"start web", web(), "setDesiredState", service.SetDesiredStateParams{PortalID: webID, State: portal.DesiredStateEnabled}},
		{"stop web", web(), "setDesiredState", service.SetDesiredStateParams{PortalID: webID, State: portal.DesiredStateStopped}},
		{"edit web 8080", web(), "setDestination", service.SetDestinationParams{PortalID: webID, Destination: portal.Destination{Kind: portal.DestinationLocalApp, Port: 8080}}},
		{"edit web HTTPS://Box.lan:8443", web(), "setDestination", service.SetDestinationParams{PortalID: webID, Destination: portal.Destination{Kind: portal.DestinationRemoteApp, Scheme: "https", Host: "box.lan", Port: 8443}}},
		{"edit web http://[fd00::1]:80", web(), "setDestination", service.SetDestinationParams{PortalID: webID, Destination: portal.Destination{Kind: portal.DestinationRemoteApp, Scheme: "http", Host: "fd00::1", Port: 80}}},
		{"edit web HTTPS://Box.lan:8443/", web(), "setDestination", service.SetDestinationParams{PortalID: webID, Destination: portal.Destination{Kind: portal.DestinationRemoteApp, Scheme: "https", Host: "box.lan", Port: 8443}}},
		{"edit web http://[fd00::1]:80/", web(), "setDestination", service.SetDestinationParams{PortalID: webID, Destination: portal.Destination{Kind: portal.DestinationRemoteApp, Scheme: "http", Host: "fd00::1", Port: 80}}},
		{"remove web --yes", web(), "removePortal", service.RemovePortalParams{PortalID: webID, Confirmed: true}},
		{"make-public web --yes", web(), "setPublicAccess", service.SetPublicAccessParams{PortalID: webID, PublicAccess: portal.PublicAccessModePublic, Confirmed: true}},
		{"make-private web", web(), "setPublicAccess", service.SetPublicAccessParams{PortalID: webID, PublicAccess: portal.PublicAccessModePrivate}},
		{"retry-public web", web(), "retryPublicAccess", service.RetryPublicAccessParams{PortalID: webID}},
		{"remove web --yes", removing, "retryRemoval", service.RetryRemovalParams{PortalID: webID}},
	} {
		f := &fake{snap: snapshot(7, tc.portal)}
		if got := cli(f, strings.Fields(tc.args)...); got.code != exitOK {
			t.Errorf("%s: %+v", tc.args, got)
			continue
		}
		last := f.calls[len(f.calls)-1]
		if last.method != tc.method || last.params != tc.params || last.mutation.ExpectedRevision != 7 || len(last.mutation.RequestID) != 36 {
			t.Errorf("%s: %s %+v %+v", tc.args, last.method, last.params, last.mutation)
		}
	}
	f := standard()
	f.reply = func(call) (any, error) { return nil, &management.Error{Code: "revisionConflict", Retryable: true} }
	got := cli(f, "stop", "web")
	if got.code != exitService || !strings.Contains(got.stderr, "revisionConflict") || len(f.calls) != 2 {
		t.Errorf("conflict: %+v %v", got, f.methods())
	}
}

func TestUncertainRecovery(t *testing.T) {
	receipt := management.Receipt{RequestID: "r", Outcome: service.OutcomeAccepted}
	for _, tc := range []struct {
		name    string
		replies []any // an error or a result, in order
		code    int
		methods []string
	}{
		{"recovered", []any{management.ErrUncertain, management.RequestResult{Receipt: &receipt}}, exitOK,
			[]string{"getSnapshot", "setDesiredState", "getRequestResult"}},
		{"resent once", []any{management.ErrUncertain, management.RequestResult{NotAccepted: true}, receipt}, exitOK,
			[]string{"getSnapshot", "setDesiredState", "getRequestResult", "setDesiredState"}},
		{"still uncertain", []any{management.ErrUncertain, management.RequestResult{NotAccepted: true}, management.ErrUncertain, management.RequestResult{NotAccepted: true}}, exitUncertain,
			[]string{"getSnapshot", "setDesiredState", "getRequestResult", "setDesiredState", "getRequestResult"}},
		{"query fails", []any{management.ErrUncertain, &management.Error{Code: "resultExpired"}}, exitUncertain,
			[]string{"getSnapshot", "setDesiredState", "getRequestResult"}},
	} {
		f := standard()
		replies := tc.replies
		// getRequestResult is not a known read to the fake, so reply answers it.
		f.reply = func(call) (any, error) {
			next := replies[0]
			replies = replies[1:]
			if err, ok := next.(error); ok {
				return nil, err
			}
			return next, nil
		}
		got := cli(f, "stop", "web", "--json")
		if got.code != tc.code || !slices.Equal(f.methods(), tc.methods) {
			t.Errorf("%s: %+v %v", tc.name, got, f.methods())
			continue
		}
		id := f.calls[1].mutation.RequestID
		for _, c := range f.calls[2:] {
			switch c.method {
			case "getRequestResult":
				if c.params.(management.RequestResultParams).RequestID != id {
					t.Errorf("%s: queried another request ID", tc.name)
				}
			default:
				if *c.mutation != *f.calls[1].mutation || c.params != f.calls[1].params {
					t.Errorf("%s: resent a different request", tc.name)
				}
			}
		}
		if tc.code == exitUncertain && !strings.Contains(got.stdout, id) {
			t.Errorf("%s: no request ID in %s", tc.name, got.stdout)
		}
	}
}

func TestConfirmation(t *testing.T) {
	for _, tc := range []struct {
		name, stdin string
		terminal    bool
		args        []string
		code        int
		accepted    bool
	}{
		{"not a terminal", "yes\n", false, nil, exitConfirm, false},
		{"JSON never prompts", "yes\n", true, []string{"--json"}, exitConfirm, false},
		{"declined", "y\n", true, nil, exitConfirm, false},
		{"end of input", "", true, nil, exitConfirm, false},
		{"typed yes", "yes\n", true, nil, exitOK, true},
		{"--yes", "", false, []string{"--yes"}, exitOK, true},
	} {
		for command, want := range map[string]struct {
			method  string
			notices []string
		}{
			"remove":      {"removePortal", []string{"Tailscale device may remain"}},
			"make-public": {"setPublicAccess", []string{"Anyone on the internet who has the URL", "tailnet policy does not protect public traffic", "needs its own security"}},
		} {
			f := standard()
			got := invoke(context.Background(), f, tc.stdin, tc.terminal, append([]string{command, "web"}, tc.args...)...)
			if got.code != tc.code || slices.Contains(f.methods(), want.method) != tc.accepted {
				t.Errorf("%s %s: %+v %v", command, tc.name, got, f.methods())
			}
			for _, notice := range want.notices {
				if !strings.Contains(got.stderr, notice) {
					t.Errorf("%s %s: no %q in %q", command, tc.name, notice, got.stderr)
				}
			}
		}
	}
}

func TestWait(t *testing.T) {
	with := func(change func(*service.PortalSnapshot)) service.PortalSnapshot {
		p := web()
		change(&p)
		return p
	}
	stopped := with(func(p *service.PortalSnapshot) {
		p.DesiredState = portal.DesiredStateStopped
		p.Connection = &service.Connection{State: portal.StateStopped, Freshness: "lastKnown"}
	})
	stopping := with(func(p *service.PortalSnapshot) {
		p.DesiredState = portal.DesiredStateStopped
		// An older problem the runtime has not yet cleared.
		p.Problem = service.ProblemStartFailed
	})
	connecting := with(func(p *service.PortalSnapshot) { p.Connection.State = portal.StateConnecting })
	awaiting := with(func(p *service.PortalSnapshot) { p.Connection.State = portal.StateAwaitingApproval })
	failed := with(func(p *service.PortalSnapshot) { p.Problem = service.ProblemStartFailed })
	closeFailed := stopped
	closeFailed.DesiredState = portal.DesiredStateEnabled
	closeFailed.Problem = service.ProblemCloseFailed
	moved := with(func(p *service.PortalSnapshot) { p.Destination.Port = 8080 })
	removing := with(func(p *service.PortalSnapshot) { p.Lifecycle = installation.LifecyclePendingRemoval })
	removalFailed := removing
	removalFailed.Problem = service.ProblemRemovalFailed
	public := func(status portal.PublicAccessStatus, change func(*service.PortalSnapshot)) service.PortalSnapshot {
		return with(func(p *service.PortalSnapshot) {
			p.PublicAccess, p.Connection.PublicAccessStatus = portal.PublicAccessModePublic, status
			if change != nil {
				change(p)
			}
		})
	}
	private := func(status portal.PublicAccessStatus) service.PortalSnapshot {
		return with(func(p *service.PortalSnapshot) { p.Connection.PublicAccessStatus = status })
	}
	publishing := public(portal.PublicAccessStatusPublishing, nil)
	enabled := public(portal.PublicAccessStatusEnabled, nil)
	blocked := public(portal.PublicAccessStatusBlocked, nil)
	oldEnabled := public(portal.PublicAccessStatusEnabled, func(p *service.PortalSnapshot) { p.Connection.Freshness = "lastKnown" })
	stoppedPublic := public(portal.PublicAccessStatusOff, func(p *service.PortalSnapshot) { p.DesiredState = portal.DesiredStateStopped })
	signIn := public(portal.PublicAccessStatusPublishing, func(p *service.PortalSnapshot) { p.Connection.State = portal.StateAuthenticating })
	publicFailed := public(portal.PublicAccessStatusOff, func(p *service.PortalSnapshot) { p.Problem = service.ProblemStartFailed })
	stuckPublic := private(portal.PublicAccessStatusEnabled)
	stuckPublic.Problem = service.ProblemCloseFailed
	noConnection := with(func(p *service.PortalSnapshot) { p.Connection = nil })
	unavailable := snapshot(8, connecting)
	unavailable.Service.Runtime = "unavailable"

	for _, tc := range []struct {
		args    string
		updates []service.Snapshot
		reason  string // "" is satisfied
	}{
		// Revision 7 predates the acceptance and must be ignored.
		{"start web", []service.Snapshot{snapshot(7, awaiting), snapshot(8, connecting), snapshot(8, web())}, ""},
		{"start web", []service.Snapshot{snapshot(8, closeFailed), snapshot(8, web())}, ""},
		{"start web", []service.Snapshot{snapshot(8, awaiting)}, "awaitingApproval"},
		{"start web", []service.Snapshot{snapshot(8, failed)}, "startFailed"},
		{"start web", []service.Snapshot{snapshot(9, stopped)}, "superseded"},
		{"start web", []service.Snapshot{unavailable}, "unavailable"},
		{"start web", []service.Snapshot{snapshot(8, connecting)}, "disconnected"},
		{"stop web", []service.Snapshot{snapshot(8, stopping), snapshot(8, stopped)}, ""},
		{"stop web", []service.Snapshot{snapshot(9, web())}, "superseded"},
		{"make-public web --yes", []service.Snapshot{snapshot(7, blocked), snapshot(8, publishing), snapshot(8, oldEnabled), snapshot(9, enabled)}, ""},
		{"make-public web --yes", []service.Snapshot{snapshot(8, publishing), snapshot(8, blocked)}, "blocked"},
		{"make-public web --yes", []service.Snapshot{snapshot(8, stoppedPublic)}, "stopped"},
		{"make-public web --yes", []service.Snapshot{snapshot(8, signIn)}, "authenticating"},
		{"make-public web --yes", []service.Snapshot{snapshot(8, publicFailed)}, "startFailed"},
		{"make-public web --yes", []service.Snapshot{snapshot(9, private(portal.PublicAccessStatusOff))}, "superseded"},
		{"retry-public web", []service.Snapshot{snapshot(8, publishing), snapshot(8, enabled)}, ""},
		{"retry-public web", []service.Snapshot{snapshot(8, blocked)}, "blocked"},
		{"retry-public web", []service.Snapshot{snapshot(9, removing)}, "pendingRemoval"},
		{"make-private web", []service.Snapshot{snapshot(7, private(portal.PublicAccessStatusOff)), snapshot(8, private(portal.PublicAccessStatusEnabled)), snapshot(8, private(portal.PublicAccessStatusOff))}, ""},
		{"make-private web", []service.Snapshot{snapshot(8, private(portal.PublicAccessStatusEnabled))}, "disconnected"},
		{"make-private web", []service.Snapshot{snapshot(8, noConnection)}, ""},
		{"make-private web", []service.Snapshot{snapshot(8, stuckPublic)}, "closeFailed"},
		{"make-private web", []service.Snapshot{snapshot(9, enabled)}, "superseded"},
		{"edit web 8080", []service.Snapshot{snapshot(8, moved)}, ""},
		{"edit web 8080", []service.Snapshot{snapshot(9, web())}, "superseded"},
		{"remove web --yes", []service.Snapshot{snapshot(8, removing), snapshot(9)}, ""},
		{"remove web --yes", []service.Snapshot{snapshot(8, removalFailed)}, "removalFailed"},
	} {
		f := standard()
		f.updates = tc.updates
		got := cli(f, append(strings.Fields(tc.args), "--wait", "--json")...)
		want, code := `"wait":{"satisfied":true}`, exitOK
		if tc.reason != "" {
			want, code = `"wait":{"satisfied":false,"reason":"`+tc.reason+`"}`, exitUnsatisfied
		}
		if got.code != code || !strings.Contains(got.stdout, want) || !strings.Contains(got.stdout, `"receipt":`) {
			t.Errorf("%s (%s): %+v", tc.args, tc.reason, got)
		}
	}
}

func TestBlockedGuidance(t *testing.T) {
	p := web()
	p.PublicAccess, p.Connection.PublicAccessStatus = portal.PublicAccessModePublic, portal.PublicAccessStatusBlocked
	f := &fake{snap: snapshot(8, p), updates: []service.Snapshot{snapshot(8, p)}}
	guidance := func(text string) bool {
		for _, want := range []string{"tailnet administrator must allow Funnel for this device", "turn on MagicDNS and HTTPS certificates", "Portico cannot change", "retry-public"} {
			if !strings.Contains(text, want) {
				return false
			}
		}
		return true
	}
	got := cli(f, "status", "web")
	if got.code != exitOK || !guidance(got.stdout) || !strings.Contains(got.stdout, "public\n") || !strings.Contains(got.stdout, "blocked\n") {
		t.Errorf("status: %+v", got)
	}
	if got := cli(f, "retry-public", "web", "--wait"); got.code != exitUnsatisfied || !guidance(got.stderr) {
		t.Errorf("wait: %+v", got)
	}
	if got := cli(f, "status", "web", "--json"); !strings.Contains(got.stdout, `"publicAccessStatus":"blocked"`) || strings.Contains(got.stdout+got.stderr, "administrator") {
		t.Errorf("JSON: %+v", got)
	}
	p.Connection.PublicAccessStatus = portal.PublicAccessStatusEnabled
	if got := cli(&fake{snap: snapshot(8, p)}, "status", "web"); !strings.Contains(got.stdout, "enabled\n") || strings.Contains(got.stdout, "administrator") {
		t.Errorf("enabled status: %+v", got)
	}
}

func TestWaitDetach(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	f := standard()
	f.hang, f.onDrained = true, cancel
	got := invoke(ctx, f, "", false, "start", "web", "--wait")
	if got.code != exitInterrupted || got.stdout != "Accepted: start web\n" || !strings.Contains(got.stderr, "stays accepted") {
		t.Errorf("%+v", got)
	}
}
