package portal

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
	"tailscale.com/ipn"
)

const funnelSource = "203.0.113.9:4242"

// funnelListener is a loopback listener whose connections look like Funnel's.
type funnelListener struct {
	net.Listener
	closed   atomic.Bool
	closeErr func() error
}

func (l *funnelListener) Accept() (net.Conn, error) {
	conn, err := l.Listener.Accept()
	if err != nil {
		return nil, err
	}
	return &ipn.FunnelConn{Conn: conn, Src: netip.MustParseAddrPort(funnelSource)}, nil
}

func (l *funnelListener) Close() error {
	// Like tsnet's, it cleans up before it closes.
	var cleanupErr error
	if l.closeErr != nil {
		cleanupErr = l.closeErr()
	}
	err := l.Listener.Close()
	l.closed.Store(true)
	if cleanupErr != nil {
		return cleanupErr
	}
	return err
}

// publicPortal is one online Portal on real loopback listeners.
type publicPortal struct {
	t          *testing.T
	runtime    *Runtime
	node       *fakeNode
	nodes      atomic.Int32
	config     Config
	privateURL string

	mu       sync.Mutex
	events   []Event
	funnels  []*funnelListener
	closeErr func() error
}

func newPublicPortal(t *testing.T, app http.Handler, mode PublicAccessMode) *publicPortal {
	t.Helper()
	server := httptest.NewServer(app)
	t.Cleanup(server.Close)
	port, _ := localAppPort(t, server.URL)
	private, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	p := &publicPortal{t: t, privateURL: "http://" + private.Addr().String()}
	p.node = &fakeNode{watcher: newFakeWatcher(), status: funnelStatus("hermes", true), realListener: private, listenFunnel: p.openFunnel}
	p.runtime = NewRuntime(t.TempDir(), func(string, string) Node {
		if p.nodes.Add(1) == 1 {
			return p.node
		}
		return &fakeNode{watcher: newFakeWatcher(), status: funnelStatus("hermes", true), listenFunnel: p.openFunnel}
	})
	t.Cleanup(func() { _ = p.runtime.Close(context.Background()) })
	p.config = Config{ID: testPortalID, Name: "hermes", Destination: localAppDestination(uint16(port)), DesiredState: DesiredStateEnabled, PublicAccess: mode}
	return p
}

func funnelStatus(name string, permitted bool) Status {
	host := name + ".example.ts.net"
	return Status{BackendState: "Running", DNSName: host + ".", CertDomains: []string{host}, FunnelPermitted: permitted}
}

func (p *publicPortal) openFunnel(context.Context) (net.Listener, error) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	funnel := &funnelListener{Listener: listener, closeErr: p.closeErr}
	p.funnels = append(p.funnels, funnel)
	return funnel, nil
}

func (p *publicPortal) emit(event Event) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.events = append(p.events, event)
	if event.Status != nil && event.Status.PublicAccessStatus != PublicAccessStatusEnabled {
		for _, funnel := range p.funnels {
			if !funnel.closed.Load() && event.Status.State != StateError {
				p.t.Errorf("status %q reported while the public listener is open", event.Status.PublicAccessStatus)
			}
		}
	}
}

func (p *publicPortal) reconcile() ReconcileOutcome {
	p.t.Helper()
	entries, err := p.runtime.Reconcile(context.Background(), []Config{p.config}, p.emit)
	if err != nil || len(entries) != 1 {
		p.t.Fatalf("Reconcile = (%+v, %v)", entries, err)
	}
	return entries[0].Outcome
}

func (p *publicPortal) mustConverge(want PublicAccessStatus) {
	p.t.Helper()
	if outcome := p.reconcile(); outcome != OutcomeConverged {
		p.t.Fatalf("outcome = %q, want converged", outcome)
	}
	if got := p.last().Status.PublicAccessStatus; got != want {
		p.t.Fatalf("public access status = %q, want %q", got, want)
	}
}

func (p *publicPortal) last() Event {
	p.mu.Lock()
	defer p.mu.Unlock()
	if len(p.events) == 0 {
		p.t.Fatal("no events")
	}
	return p.events[len(p.events)-1]
}

func (p *publicPortal) funnel() *funnelListener {
	p.mu.Lock()
	defer p.mu.Unlock()
	if len(p.funnels) == 0 {
		p.t.Fatal("no public listener was opened")
	}
	return p.funnels[len(p.funnels)-1]
}

func (p *publicPortal) publicURL() string { return "http://" + p.funnel().Addr().String() }

func (p *publicPortal) funnelCalls() int {
	p.node.mu.Lock()
	defer p.node.mu.Unlock()
	return p.node.funnelCalls
}

// notify changes the node's status and wakes the watcher.
func (p *publicPortal) notify(status Status) {
	p.node.mu.Lock()
	p.node.status = status
	p.node.mu.Unlock()
	p.node.watcher.send(Notification{})
}

func (p *publicPortal) waitFor(description string, ok func(Event) bool) {
	p.t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for !ok(p.last()) {
		if time.Now().After(deadline) {
			p.t.Fatalf("timed out waiting for %s; last event %+v", description, p.last())
		}
		time.Sleep(time.Millisecond)
	}
}

func get(url string) (string, error) {
	client := &http.Client{Transport: &http.Transport{DisableKeepAlives: true}, Timeout: 2 * time.Second}
	response, err := client.Get(url)
	if err != nil {
		return "", err
	}
	defer response.Body.Close()
	body, err := io.ReadAll(response.Body)
	return string(body), err
}

func (p *publicPortal) assertServes(url string) {
	p.t.Helper()
	if body, err := get(url); err != nil || body != "app" {
		p.t.Fatalf("GET = (%q, %v), want the app", body, err)
	}
}

var appHandler = http.HandlerFunc(func(writer http.ResponseWriter, _ *http.Request) { _, _ = io.WriteString(writer, "app") })

func TestPublicAccessSwitchesBesideThePrivateListener(t *testing.T) {
	p := newPublicPortal(t, appHandler, PublicAccessModePrivate)
	p.mustConverge(PublicAccessStatusOff)
	for attempt := uint64(1); attempt <= 2; attempt++ {
		p.config.PublicAccess, p.config.PublicAccessAttempt = PublicAccessModePublic, attempt
		p.mustConverge(PublicAccessStatusEnabled)
		if got := p.last().PublicAccessAttempt; got != attempt {
			t.Fatalf("event attempt = %d, want %d", got, attempt)
		}
		p.assertServes(p.publicURL())
		p.assertServes(p.privateURL)

		p.config.PublicAccess = PublicAccessModePrivate
		p.mustConverge(PublicAccessStatusOff)
		if _, err := get(p.publicURL()); err == nil {
			t.Fatal("the public listener still answers after make-private")
		}
		p.assertServes(p.privateURL)
	}
	if p.nodes.Load() != 1 || p.node.listenAddress != ":443" {
		t.Fatalf("nodes = %d, want the original one", p.nodes.Load())
	}
	if url := p.last().Status.PortalURL; url != "https://hermes.example.ts.net/" {
		t.Fatalf("Portal URL = %q", url)
	}
}

func TestPublicDestinationChangeReachesBothServers(t *testing.T) {
	p := newPublicPortal(t, http.NotFoundHandler(), PublicAccessModePublic)
	p.mustConverge(PublicAccessStatusEnabled)
	replacement := httptest.NewServer(appHandler)
	defer replacement.Close()
	port, _ := localAppPort(t, replacement.URL)
	p.config.Destination = localAppDestination(uint16(port))
	p.mustConverge(PublicAccessStatusEnabled)
	p.assertServes(p.publicURL())
	p.assertServes(p.privateURL)
	if p.funnelCalls() != 1 {
		t.Fatalf("a destination change published %d times, want 1", p.funnelCalls())
	}
}

func TestFailedFunnelLeavesPrivateServingUntilANewAttempt(t *testing.T) {
	timeout := publicAccessTimeout
	t.Cleanup(func() { publicAccessTimeout = timeout })
	publicAccessTimeout = 50 * time.Millisecond
	for name, listen := range map[string]func(context.Context) (net.Listener, error){
		"denied": func(context.Context) (net.Listener, error) { return nil, errors.New("Funnel not available") },
		"hanging": func(ctx context.Context) (net.Listener, error) {
			<-ctx.Done()
			return nil, ctx.Err()
		},
	} {
		for _, fresh := range []bool{true, false} {
			t.Run(name+map[bool]string{true: " at start", false: " while running"}[fresh], func(t *testing.T) {
				p := newPublicPortal(t, appHandler, PublicAccessModePublic)
				p.node.listenFunnel = listen
				if !fresh {
					p.config.PublicAccess = PublicAccessModePrivate
					p.mustConverge(PublicAccessStatusOff)
					p.config.PublicAccess, p.config.PublicAccessAttempt = PublicAccessModePublic, 1
				}
				started := time.Now()
				p.mustConverge(PublicAccessStatusBlocked)
				if elapsed := time.Since(started); elapsed > time.Second {
					t.Fatalf("the attempt took %v", elapsed)
				}
				p.assertServes(p.privateURL)

				// Neither an unrelated reconcile nor a notification tries again.
				p.node.mu.Lock()
				p.node.listenFunnel = p.openFunnel
				p.node.mu.Unlock()
				p.config.Destination.Port++
				p.mustConverge(PublicAccessStatusBlocked)
				p.config.Destination.Port--
				p.mustConverge(PublicAccessStatusBlocked)
				seen := len(p.events)
				p.notify(funnelStatus("hermes", true))
				p.waitFor("the notification", func(Event) bool { p.mu.Lock(); defer p.mu.Unlock(); return len(p.events) > seen })
				if p.last().Status.PublicAccessStatus != PublicAccessStatusBlocked || p.funnelCalls() != 1 {
					t.Fatalf("status %q after %d attempts, want blocked after 1", p.last().Status.PublicAccessStatus, p.funnelCalls())
				}

				p.config.PublicAccessAttempt++
				p.mustConverge(PublicAccessStatusEnabled)
				p.assertServes(p.publicURL())
				if p.nodes.Load() != 1 {
					t.Fatal("the retry replaced the node")
				}
			})
		}
	}
}

func TestPublicAccessWaitsForAnOnlineNode(t *testing.T) {
	p := newPublicPortal(t, appHandler, PublicAccessModePublic)
	p.node.status = Status{BackendState: "NeedsLogin"}
	p.mustConverge(PublicAccessStatusPublishing)
	p.notify(funnelStatus("hermes", true))
	p.waitFor("Enabled", func(e Event) bool { return e.Status.PublicAccessStatus == PublicAccessStatusEnabled })
	p.assertServes(p.publicURL())
}

func TestWithdrawnPermissionClosesThePublicListener(t *testing.T) {
	p := newPublicPortal(t, appHandler, PublicAccessModePublic)
	p.mustConverge(PublicAccessStatusEnabled)

	// A disconnected node can lack the capability for a moment.
	p.notify(Status{BackendState: "Starting"})
	p.waitFor("connecting", func(e Event) bool { return e.Status.State == StateConnecting })
	if p.funnel().closed.Load() || p.last().Status.PublicAccessStatus != PublicAccessStatusEnabled {
		t.Fatal("a disconnected node lost its public listener")
	}

	p.notify(funnelStatus("hermes", false))
	p.waitFor("Blocked", func(e Event) bool { return e.Status.PublicAccessStatus == PublicAccessStatusBlocked })
	if _, err := get(p.publicURL()); err == nil {
		t.Fatal("the public listener still answers after the withdrawal")
	}
	p.assertServes(p.privateURL)

	// The permission's return does not publish on its own.
	seen := len(p.events)
	p.notify(funnelStatus("hermes", true))
	p.waitFor("the notification", func(Event) bool { p.mu.Lock(); defer p.mu.Unlock(); return len(p.events) > seen })
	if p.last().Status.PublicAccessStatus != PublicAccessStatusBlocked || p.funnelCalls() != 1 {
		t.Fatal("a Blocked Portal published without a retry")
	}
}

func TestRenamedNodeIsPublishedAgain(t *testing.T) {
	p := newPublicPortal(t, appHandler, PublicAccessModePublic)
	p.mustConverge(PublicAccessStatusEnabled)
	first := p.funnel()
	p.notify(funnelStatus("hermes-1", true))
	p.waitFor("the new URL", func(e Event) bool { return e.Status.PortalURL == "https://hermes-1.example.ts.net/" })
	if p.last().Status.PublicAccessStatus != PublicAccessStatusEnabled || !first.closed.Load() || p.funnelCalls() != 2 {
		t.Fatalf("status %q, first closed %v, attempts %d", p.last().Status.PublicAccessStatus, first.closed.Load(), p.funnelCalls())
	}
}

func TestTeardownClosesThePublicListenerFirst(t *testing.T) {
	for name, teardown := range map[string]func(*publicPortal) error{
		"stop": func(p *publicPortal) error {
			p.config.DesiredState = DesiredStateStopped
			if p.reconcile() != OutcomeConverged {
				return errors.New("not converged")
			}
			return nil
		},
		"removal": func(p *publicPortal) error {
			if err := os.MkdirAll(p.runtime.stateRoot, 0o700); err != nil {
				return err
			}
			return p.runtime.RemovePortal(context.Background(), testPortalID)
		},
		"close": func(p *publicPortal) error { return p.runtime.Close(context.Background()) },
	} {
		t.Run(name, func(t *testing.T) {
			p := newPublicPortal(t, appHandler, PublicAccessModePublic)
			p.mustConverge(PublicAccessStatusEnabled)
			closedBeforeNode := false
			funnel := p.funnel()
			p.node.observeClose = func() { closedBeforeNode = funnel.closed.Load() }
			if err := teardown(p); err != nil {
				t.Fatal(err)
			}
			if !closedBeforeNode {
				t.Fatal("the node closed before the public listener")
			}
			for _, event := range p.events {
				if event.Status.State == StateError {
					t.Fatalf("an intentional close failed the Portal: %+v", event)
				}
			}
		})
	}
}

func TestPublicToPrivateRemoteAppIsNeverPublic(t *testing.T) {
	p := newPublicPortal(t, appHandler, PublicAccessModePrivate)
	var served atomic.Bool
	p.runtime.proxyForDestination = func(destination Destination) (http.Handler, error) {
		if destination.Kind == DestinationRemoteApp {
			if !p.funnel().closed.Load() {
				served.Store(true)
			}
		}
		return appHandler, nil
	}
	p.config.PublicAccess = PublicAccessModePublic
	p.mustConverge(PublicAccessStatusEnabled)
	p.config.PublicAccess = PublicAccessModePrivate
	p.config.Destination = Destination{Kind: DestinationRemoteApp, Scheme: "https", Host: "app.example.com", Port: 443}
	p.mustConverge(PublicAccessStatusOff)
	if served.Load() {
		t.Fatal("the Remote App replaced the destination while the public listener was open")
	}
	p.assertServes(p.privateURL)
	if p.funnelCalls() != 1 {
		t.Fatalf("published %d times, want 1", p.funnelCalls())
	}
}

func TestMakePrivateEndsOpenPublicTraffic(t *testing.T) {
	p := newPublicPortal(t, http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		if isUpgradeRequest(request) {
			echoWebSocket(t, writer, request, "")
			return
		}
		// More than the socket buffers hold, for a client that never reads.
		chunk := make([]byte, 1<<20)
		for range 64 {
			if _, err := writer.Write(chunk); err != nil {
				return
			}
		}
	}), PublicAccessModePublic)
	p.mustConverge(PublicAccessStatusEnabled)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	socket, _, err := websocket.Dial(ctx, p.publicURL(), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer socket.CloseNow()
	assertWebSocketEcho(t, ctx, socket, "hello")
	stalled, err := net.Dial("tcp", p.funnel().Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer stalled.Close()
	if _, err := io.WriteString(stalled, "GET / HTTP/1.1\r\nHost: hermes\r\n\r\n"); err != nil {
		t.Fatal(err)
	}
	if _, err := io.ReadFull(stalled, make([]byte, 16)); err != nil {
		t.Fatal(err)
	}
	time.Sleep(50 * time.Millisecond) // let the response fill the socket buffers

	p.config.PublicAccess = PublicAccessModePrivate
	started := time.Now()
	p.mustConverge(PublicAccessStatusOff)
	if elapsed := time.Since(started); elapsed > time.Second {
		t.Fatalf("a client that stops reading delayed make-private by %v", elapsed)
	}
	if _, _, err := socket.Read(ctx); err == nil || ctx.Err() != nil {
		t.Fatalf("public WebSocket after make-private: %v", err)
	}
	if p.nodes.Load() != 1 {
		t.Fatal("make-private replaced the node")
	}
}

func TestFailedPublicCloseRestartsThePortalPrivate(t *testing.T) {
	p := newPublicPortal(t, appHandler, PublicAccessModePublic)
	var closes atomic.Int32
	p.closeErr = func() error {
		if closes.Add(1) == 1 {
			return errors.New("serve config is not writable")
		}
		return nil
	}
	p.mustConverge(PublicAccessStatusEnabled)
	p.config.PublicAccess = PublicAccessModePrivate
	p.mustConverge(PublicAccessStatusOff)
	if p.nodes.Load() != 2 || p.funnelCalls() != 1 {
		t.Fatalf("nodes = %d, attempts = %d; want a private restart", p.nodes.Load(), p.funnelCalls())
	}

	stuck := newPublicPortal(t, appHandler, PublicAccessModePublic)
	stuck.closeErr = func() error { return errors.New("serve config is not writable") }
	stuck.mustConverge(PublicAccessStatusEnabled)
	stuck.config.PublicAccess = PublicAccessModePrivate
	if outcome := stuck.reconcile(); outcome != OutcomeCloseFailed {
		t.Fatalf("outcome = %q, want closeFailed", outcome)
	}
	if stuck.last().Status.PublicAccessStatus == PublicAccessStatusOff {
		t.Fatal("Off reported although the public listener did not close")
	}
}

func TestUnexpectedPublicExitFailsThePortal(t *testing.T) {
	p := newPublicPortal(t, appHandler, PublicAccessModePublic)
	p.mustConverge(PublicAccessStatusEnabled)
	_ = p.funnel().Listener.Close()
	p.waitFor("the failure", func(e Event) bool { return e.Status.State == StateError })
	if got := p.last().Status.PublicAccessStatus; got != PublicAccessStatusOff {
		t.Fatalf("status after a failure = %q, want off", got)
	}
}

func TestNodeFailureStopsPublicTrafficBeforeOffIsReported(t *testing.T) {
	var requests atomic.Int32
	p := newPublicPortal(t, http.HandlerFunc(func(http.ResponseWriter, *http.Request) { requests.Add(1) }), PublicAccessModePublic)
	release := make(chan struct{})
	p.closeErr = func() error { <-release; return nil }
	p.mustConverge(PublicAccessStatusEnabled)
	public := p.runtime.portal(testPortalID).public
	reported := make(chan int, 1)
	p.runtime.portal(testPortalID).emit = func(Event) {
		recorder := httptest.NewRecorder()
		public.server.Handler.ServeHTTP(recorder, httptest.NewRequest(http.MethodGet, "/", nil))
		reported <- recorder.Code
	}
	p.runtime.portal(testPortalID).fail()
	if code := <-reported; code != http.StatusServiceUnavailable || requests.Load() != 0 {
		t.Fatalf("public request once Off was reported = %d with %d reaching the app", code, requests.Load())
	}
	close(release)
}

func TestLateStatusEventDoesNotReplaceANewerOne(t *testing.T) {
	var got []PublicAccessStatus
	portal := &portalRuntime{phase: portalRunning, config: &Config{ID: testPortalID}, emit: func(e Event) { got = append(got, e.Status.PublicAccessStatus) }}
	older := portal.statusEventLocked(StatusEvent{State: StateOnline, PublicAccessStatus: PublicAccessStatusEnabled})
	newer := portal.statusEventLocked(StatusEvent{State: StateOnline, PublicAccessStatus: PublicAccessStatusOff})
	portal.emitEvent(newer)
	portal.emitEvent(older)
	if len(got) != 1 || got[0] != PublicAccessStatusOff {
		t.Fatalf("delivered %v, want only the newer Off", got)
	}
}

func TestProxiesDropTailscaleHeadersAndReportTheFunnelSource(t *testing.T) {
	seen := make(chan http.Header, 1)
	app := httptest.NewServer(http.HandlerFunc(func(_ http.ResponseWriter, request *http.Request) { seen <- request.Header.Clone() }))
	defer app.Close()
	port, _ := localAppPort(t, app.URL)
	remote := remoteAppDestination(t, app)
	for name, destination := range map[string]Destination{"Local App": localAppDestination(uint16(port)), "Remote App": remote} {
		t.Run(name, func(t *testing.T) {
			var handler http.Handler
			var err error
			if destination.Kind == DestinationRemoteApp {
				handler, err = trustedRemoteProxy(t, destination, app)
			} else {
				handler, err = newDestinationProxy(destination)
			}
			if err != nil {
				t.Fatal(err)
			}
			listener, err := net.Listen("tcp", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			server := startProxyServer(context.Background(), &funnelListener{Listener: listener}, handler, nil)
			defer server.close(context.Background())
			request, _ := http.NewRequest(http.MethodGet, "http://"+listener.Addr().String(), nil)
			for _, header := range []string{"Tailscale-User-Login", "tailscale-user-name", "Tailscale_User_Login", "TAILSCALE-Funnel-Request"} {
				request.Header[header] = []string{"attacker@example.com"}
			}
			request.Header.Set("X-Tailscale-Note", "kept")
			response, err := http.DefaultClient.Do(request)
			if err != nil {
				t.Fatal(err)
			}
			response.Body.Close()
			header := <-seen
			for key := range header {
				if strings.HasPrefix(strings.ToLower(key), "tailscale") {
					t.Errorf("%s reached the destination", key)
				}
			}
			if header.Get("X-Tailscale-Note") != "kept" || header.Get("X-Forwarded-For") != "203.0.113.9" {
				t.Errorf("headers = %v", header)
			}
		})
	}
}

// reconcileWithin reconciles config with its own deadline, for passes that
// overlap or that the caller gives up on.
func (p *publicPortal) reconcileWithin(timeout time.Duration, config Config) ReconcileOutcome {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	entries, err := p.runtime.Reconcile(ctx, []Config{config}, p.emit)
	if err != nil || len(entries) != 1 {
		p.t.Errorf("Reconcile = (%+v, %v)", entries, err)
		return ""
	}
	return entries[0].Outcome
}

func (p *publicPortal) eventsSince(index int) []Event {
	p.mu.Lock()
	defer p.mu.Unlock()
	return append([]Event(nil), p.events[index:]...)
}

func TestStopDuringAPublicCloseReportsOnlyTheStop(t *testing.T) {
	for name, test := range map[string]struct {
		status   Status
		closeErr error
		want     ReconcileOutcome
	}{
		"withdrawal, clean close":   {funnelStatus("hermes", false), nil, OutcomeConverged},
		"withdrawal, failing close": {funnelStatus("hermes", false), errors.New("serve config is not writable"), OutcomeCloseFailed},
		"rename, clean close":       {funnelStatus("hermes-1", true), nil, OutcomeConverged},
	} {
		t.Run(name, func(t *testing.T) {
			p := newPublicPortal(t, appHandler, PublicAccessModePublic)
			entered, release := make(chan struct{}), make(chan struct{})
			var once sync.Once
			p.closeErr = func() error {
				once.Do(func() { close(entered) })
				<-release
				return test.closeErr
			}
			p.mustConverge(PublicAccessStatusEnabled)
			seen := len(p.eventsSince(0))
			p.notify(test.status)
			<-entered

			stop := p.config
			stop.DesiredState = DesiredStateStopped
			outcome := make(chan ReconcileOutcome, 1)
			go func() { outcome <- p.reconcileWithin(5*time.Second, stop) }()
			// Stop holds the gate once the watcher has given up on the close.
			portal := p.runtime.portal(testPortalID)
			for deadline := time.Now().Add(2 * time.Second); ; time.Sleep(time.Millisecond) {
				if phase, _, _ := portal.snapshot(); phase == portalClosing {
					break
				}
				if time.Now().After(deadline) {
					t.Fatal("Stop did not take over the close")
				}
			}
			close(release)
			if got := <-outcome; got != test.want {
				t.Fatalf("Stop = %q, want %q", got, test.want)
			}
			if events := p.eventsSince(seen); len(events) != 0 {
				t.Fatalf("the interrupted close was reported as %+v", events[0].Status)
			}
		})
	}
}

func TestFailedWithdrawalCloseFailsALivePortal(t *testing.T) {
	p := newPublicPortal(t, appHandler, PublicAccessModePublic)
	p.closeErr = func() error { return errors.New("serve config is not writable") }
	p.mustConverge(PublicAccessStatusEnabled)
	p.notify(funnelStatus("hermes", false))
	p.waitFor("the failure", func(e Event) bool { return e.Status.State == StateError })
}

func TestStopDuringAPublishFailsTheStart(t *testing.T) {
	for _, running := range []bool{false, true} {
		for name, end := range map[string]func(*publicPortal) error{
			"stop": func(p *publicPortal) error {
				stop := p.config
				stop.DesiredState = DesiredStateStopped
				if outcome := p.reconcileWithin(5*time.Second, stop); outcome != OutcomeConverged {
					return errors.New("Stop = " + string(outcome))
				}
				return nil
			},
			"close": func(p *publicPortal) error { return p.runtime.Close(context.Background()) },
		} {
			t.Run(name+map[bool]string{false: " at start", true: " while running"}[running], func(t *testing.T) {
				p := newPublicPortal(t, appHandler, PublicAccessModePrivate)
				entered := make(chan struct{})
				p.node.listenFunnel = func(ctx context.Context) (net.Listener, error) {
					close(entered)
					<-ctx.Done()
					return nil, ctx.Err()
				}
				if running {
					p.mustConverge(PublicAccessStatusOff)
				}
				seen := len(p.eventsSince(0))
				p.config.PublicAccess, p.config.PublicAccessAttempt = PublicAccessModePublic, 1
				outcome := make(chan ReconcileOutcome, 1)
				go func() { outcome <- p.reconcileWithin(5*time.Second, p.config) }()
				<-entered
				if err := end(p); err != nil {
					t.Fatal(err)
				}
				if got := <-outcome; got != OutcomeStartFailed {
					t.Fatalf("the interrupted publish = %q, want startFailed", got)
				}
				for _, event := range p.eventsSince(seen) {
					if event.Status.State != StateError {
						t.Fatalf("the interrupted publish was reported as %+v", event.Status)
					}
				}
			})
		}
	}
}

func TestPublishOutlastingItsCallerIsNotBlocked(t *testing.T) {
	p := newPublicPortal(t, appHandler, PublicAccessModePrivate)
	p.mustConverge(PublicAccessStatusOff)
	p.node.mu.Lock()
	p.node.listenFunnel = func(ctx context.Context) (net.Listener, error) { <-ctx.Done(); return nil, ctx.Err() }
	p.node.mu.Unlock()
	p.config.PublicAccess, p.config.PublicAccessAttempt = PublicAccessModePublic, 1
	if outcome := p.reconcileWithin(50*time.Millisecond, p.config); outcome != OutcomeStartFailed {
		t.Fatalf("outcome = %q, want startFailed", outcome)
	}
	if got := p.last().Status; got.State != StateOnline || got.PublicAccessStatus != PublicAccessStatusPublishing {
		t.Fatalf("status = %+v, want online and publishing", got)
	}
	p.assertServes(p.privateURL)

	// The attempt has no outcome yet, so the next pass finishes it.
	p.node.mu.Lock()
	p.node.listenFunnel = p.openFunnel
	p.node.mu.Unlock()
	p.mustConverge(PublicAccessStatusEnabled)
	p.assertServes(p.publicURL())
}

func TestTimedOutStopForwardsNothingAndStartsAgain(t *testing.T) {
	var requests atomic.Int32
	p := newPublicPortal(t, http.HandlerFunc(func(http.ResponseWriter, *http.Request) { requests.Add(1) }), PublicAccessModePublic)
	p.mustConverge(PublicAccessStatusEnabled)
	portal := p.runtime.portal(testPortalID)
	if err := portal.acquire(context.Background()); err != nil {
		t.Fatal(err)
	}
	stop := p.config
	stop.DesiredState = DesiredStateStopped
	if outcome := p.reconcileWithin(50*time.Millisecond, stop); outcome != OutcomeCloseFailed {
		t.Fatalf("Stop = %q, want closeFailed", outcome)
	}
	_, _ = get(p.publicURL())
	if requests.Load() != 0 {
		t.Fatal("a public request reached the app after closeFailed")
	}
	portal.release()
	p.mustConverge(PublicAccessStatusEnabled)
	if p.nodes.Load() != 2 {
		t.Fatal("a Portal whose run had ended was reported as running")
	}
}

func TestProxyCloseStopsForwardingBeforeItWaits(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	server := startProxyServer(context.Background(), listener, appHandler, nil)
	<-server.closeGate // another close is in progress
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := server.close(ctx); !errors.Is(err, context.Canceled) {
		t.Fatalf("close = %v, want canceled", err)
	}
	if body, _ := get("http://" + listener.Addr().String()); body == "app" {
		t.Fatal("the proxy still forwards after close returned")
	}
	server.closeGate <- struct{}{}
	if err := server.close(context.Background()); err != nil {
		t.Fatal(err)
	}
}
