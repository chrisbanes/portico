package portal

import (
	"bufio"
	"context"
	"crypto/tls"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"tailscale.com/envknob"
	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/net/netns"
	"tailscale.com/net/stun/stuntest"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
	"tailscale.com/tstest/integration/testcontrol"
	"tailscale.com/types/logger"
)

func TestTSNetStatusMapsNeedsLoginWithoutHTTPSReadiness(t *testing.T) {
	mapped := mapTSNetStatus(&ipnstate.Status{BackendState: "NeedsLogin"})
	if mapped.BackendState != "NeedsLogin" {
		t.Fatalf("mapped status = %+v, want NeedsLogin", mapped)
	}
	if err := validateHTTPSReadiness(mapped); err == nil {
		t.Fatal("HTTPS readiness accepted a node without MagicDNS or certificate state")
	}
}

func TestTSNetHTTPSReadinessAcceptsAssignedCertificateDomain(t *testing.T) {
	status := Status{
		MagicDNSSuffix: "example.ts.net",
		DNSName:        "hermes.example.ts.net.",
		CertDomains:    []string{"hermes.example.ts.net"},
	}
	if err := validateHTTPSReadiness(status); err != nil {
		t.Fatalf("validateHTTPSReadiness = %v", err)
	}
}

func TestTSNetHTTPSReadinessRejectsIncompleteCertificateState(t *testing.T) {
	for name, status := range map[string]Status{
		"missing MagicDNS suffix": {
			DNSName:     "hermes.example.ts.net.",
			CertDomains: []string{"hermes.example.ts.net"},
		},
		"missing assigned DNS name": {
			MagicDNSSuffix: "example.ts.net",
			CertDomains:    []string{"hermes.example.ts.net"},
		},
		"missing assigned certificate domain": {
			MagicDNSSuffix: "example.ts.net",
			DNSName:        "hermes.example.ts.net.",
			CertDomains:    []string{"other.example.ts.net"},
		},
	} {
		t.Run(name, func(t *testing.T) {
			if err := validateHTTPSReadiness(status); err == nil {
				t.Fatalf("validateHTTPSReadiness(%+v) = nil, want rejection", status)
			}
		})
	}
}

func TestTSNetStatusMapsFunnelPermission(t *testing.T) {
	permitted := tailcfg.NodeCapMap{
		tailcfg.CapabilityHTTPS:                           nil,
		tailcfg.NodeAttrFunnel:                            nil,
		tailcfg.CapabilityFunnelPorts + "?ports=443,8443": nil,
	}
	otherPort := tailcfg.NodeCapMap{
		tailcfg.CapabilityHTTPS:                       nil,
		tailcfg.NodeAttrFunnel:                        nil,
		tailcfg.CapabilityFunnelPorts + "?ports=8443": nil,
	}
	for name, test := range map[string]struct {
		self *ipnstate.PeerStatus
		want bool
	}{
		"no self":    {nil, false},
		"no grant":   {&ipnstate.PeerStatus{}, false},
		"other port": {&ipnstate.PeerStatus{CapMap: otherPort}, false},
		"permitted":  {&ipnstate.PeerStatus{CapMap: permitted}, true},
	} {
		if got := mapTSNetStatus(&ipnstate.Status{Self: test.self}).FunnelPermitted; got != test.want {
			t.Errorf("%s: FunnelPermitted = %v, want %v", name, got, test.want)
		}
	}
}

func TestLateFunnelListenerIsClosedBeforeAnotherAttempt(t *testing.T) {
	var attempt funnelAttempt
	ctx, cancel := context.WithCancel(t.Context())
	release := make(chan struct{})
	late := newFakeListener()
	result := make(chan error, 1)
	go func() {
		_, err := attempt.listen(ctx, func() (net.Listener, error) { <-release; return late, nil })
		result <- err
	}()
	cancel()
	if err := waitForError(t, result, "the cancelled attempt"); !errors.Is(err, context.Canceled) {
		t.Fatalf("cancelled attempt = %v", err)
	}
	open := func() (net.Listener, error) { return newFakeListener(), nil }
	if _, err := attempt.listen(t.Context(), open); err == nil {
		t.Fatal("a second attempt ran beside a pending one")
	}
	close(release)
	waitForSignal(t, late.done, "the late listener to close")
	deadline := time.Now().Add(2 * time.Second)
	for attempt.pending.Load() && time.Now().Before(deadline) {
		time.Sleep(time.Millisecond)
	}
	for range 2 {
		if _, err := attempt.listen(t.Context(), open); err != nil {
			t.Fatalf("attempt after the cleanup = %v", err)
		}
	}
}

// TestTSNetFunnelListenerBesideThePrivateOne runs a real tsnet node against a
// local control server.
func TestTSNetFunnelListenerBesideThePrivateOne(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	// The node plays Funnel's relay to itself, which needs no DERP server;
	// one would need modules that Portico does not use.
	envknob.Setenv("TS_ALLOW_SELF_INGRESS", "true")
	t.Cleanup(func() { envknob.Setenv("TS_ALLOW_SELF_INGRESS", "") })
	netns.SetEnabled(false)
	t.Cleanup(func() { netns.SetEnabled(true) })
	stunAddress, closeSTUN := stuntest.Serve(t)
	t.Cleanup(closeSTUN)
	control := &testcontrol.Server{
		DERPMap: &tailcfg.DERPMap{Regions: map[int]*tailcfg.DERPRegion{1: {RegionID: 1, RegionCode: "test", Nodes: []*tailcfg.DERPNode{{
			Name: "1a", RegionID: 1, HostName: "127.0.0.1", IPv4: "127.0.0.1", IPv6: "none",
			STUNPort: stunAddress.Port, STUNTestIP: "127.0.0.1", DERPPort: 1, InsecureForTests: true,
		}}}}},
		DNSConfig:      &tailcfg.DNSConfig{Proxied: true},
		MagicDNSDomain: "tail-scale.ts.net",
		Logf:           logger.Discard,
	}
	control.HTTPTestServer = httptest.NewServer(control)
	t.Cleanup(control.HTTPTestServer.Close)

	node := NewTSNetNode(t.TempDir(), "hermes").(*tsnetNode)
	node.server.ControlURL = control.HTTPTestServer.URL
	t.Cleanup(func() { _ = node.Close() })
	if err := node.Start(); err != nil {
		t.Fatal(err)
	}
	if status, err := node.Up(ctx); err != nil || !status.FunnelPermitted {
		t.Fatalf("Up = (%+v, %v), want Funnel permission", status, err)
	}
	self, err := node.client.StatusWithoutPeers(ctx)
	if err != nil {
		t.Fatal(err)
	}
	dialPrivate := func() error {
		conn, err := node.server.Dial(ctx, "tcp", net.JoinHostPort(self.TailscaleIPs[0].String(), "443"))
		if err == nil {
			t.Cleanup(func() { _ = conn.Close() })
		}
		return err
	}
	// dialIngress connects as Tailscale's Funnel relay does.
	dialIngress := func() int {
		t.Helper()
		target := strings.TrimPrefix(self.Self.PeerAPIURL[0], "http://")
		conn, err := node.server.Dial(ctx, "tcp", target)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = conn.Close() })
		request, _ := http.NewRequest(http.MethodPost, "/v0/ingress", nil)
		request.Host = target
		request.Header.Set("Tailscale-Ingress-Src", funnelSource)
		request.Header.Set("Tailscale-Ingress-Target", "hermes.tail-scale.ts.net:443")
		if err := request.Write(conn); err != nil {
			t.Fatal(err)
		}
		response, err := http.ReadResponse(bufio.NewReader(conn), request)
		if err != nil {
			t.Fatal(err)
		}
		return response.StatusCode
	}
	accept := func(listener net.Listener) <-chan net.Conn {
		accepted := make(chan net.Conn, 4)
		go func() {
			for {
				conn, err := listener.Accept()
				if err != nil {
					return
				}
				accepted <- conn
			}
		}()
		return accepted
	}
	receive := func(accepted <-chan net.Conn) net.Conn {
		t.Helper()
		select {
		case conn := <-accepted:
			return conn
		case <-ctx.Done():
			t.Fatal("no connection was accepted")
			return nil
		}
	}
	assertNoServeConfig := func() {
		t.Helper()
		config, err := node.client.GetServeConfig(ctx)
		if err != nil || config.IsFunnelOn() {
			t.Fatalf("serve config = (%+v, %v), want Funnel off", config, err)
		}
	}

	private, err := node.Listen("tcp", ":443")
	if err != nil {
		t.Fatal(err)
	}
	privateConns := accept(private)
	if code := dialIngress(); code == http.StatusSwitchingProtocols {
		t.Fatal("a private Portal accepted Funnel ingress")
	}
	funnel, err := node.ListenFunnel(ctx)
	if err != nil {
		t.Fatal(err)
	}
	funnelConns := accept(funnel)
	if err := dialPrivate(); err != nil {
		t.Fatal(err)
	}
	if _, public := receive(privateConns).(*ipn.FunnelConn); public {
		t.Fatal("the private listener accepted a Funnel connection")
	}
	if code := dialIngress(); code != http.StatusSwitchingProtocols {
		t.Fatalf("ingress = %d, want 101", code)
	}
	public, ok := receive(funnelConns).(*tls.Conn)
	if !ok {
		t.Fatal("the Funnel connection is not TLS")
	}
	if conn, ok := public.NetConn().(*ipn.FunnelConn); !ok || conn.Src.String() != funnelSource {
		t.Fatalf("Funnel connection = %+v, want source %s", conn, funnelSource)
	}

	if err := funnel.Close(); err != nil {
		t.Fatal(err)
	}
	assertNoServeConfig()
	if code := dialIngress(); code == http.StatusSwitchingProtocols {
		t.Fatal("ingress still succeeds after the Funnel listener closed")
	}
	if err := dialPrivate(); err != nil {
		t.Fatal(err)
	}
	receive(privateConns)

	// An attempt that fails after tsnet allows Funnel leaves nothing allowed.
	occupied, err := node.server.ListenFunnel("tcp", ":443", tsnet.FunnelOnly())
	if err != nil {
		t.Fatal(err)
	}
	if err := node.client.SetServeConfig(ctx, new(ipn.ServeConfig)); err != nil {
		t.Fatal(err)
	}
	if _, err := node.ListenFunnel(ctx); err == nil {
		t.Fatal("ListenFunnel succeeded on an occupied port")
	}
	assertNoServeConfig()
	_ = occupied.Close()

	// The watcher the runtime uses reports a withdrawn permission.
	watcher, err := node.Watch(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer watcher.Close()
	withdrawn := control.Node(self.Self.PublicKey)
	withdrawn.Capabilities = []tailcfg.NodeCapability{tailcfg.CapabilityHTTPS}
	control.UpdateNode(withdrawn)
	for {
		if _, err := watcher.Next(); err != nil {
			t.Fatalf("no notification led to the withdrawn permission: %v", err)
		}
		status, err := node.Status(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if !status.FunnelPermitted {
			break
		}
	}
}
