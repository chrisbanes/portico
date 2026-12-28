package portal

import (
	"context"
	"crypto/tls"
	"errors"
	"net"
	"os"
	"strings"
	"sync/atomic"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tsnet"
)

type tsnetNode struct {
	server *tsnet.Server
	client *local.Client
	funnel funnelAttempt
}

func NewTSNetNode(dir, hostname string) Node {
	discard := func(string, ...any) {}
	return &tsnetNode{server: &tsnet.Server{
		Dir:       dir,
		Hostname:  hostname,
		Ephemeral: false,
		UserLogf:  discard,
		Logf:      discard,
	}}
}

func (n *tsnetNode) Start() error {
	if err := os.MkdirAll(n.server.Dir, 0o700); err != nil {
		return err
	}
	if err := os.Chmod(n.server.Dir, 0o700); err != nil {
		return err
	}
	if err := n.server.Start(); err != nil {
		return err
	}
	client, err := n.server.LocalClient()
	if err != nil {
		return err
	}
	n.client = client
	return nil
}

func (n *tsnetNode) Status(ctx context.Context) (Status, error) {
	if n.client == nil {
		return Status{}, errors.New("tsnet node is not started")
	}
	status, err := n.client.StatusWithoutPeers(ctx)
	if err != nil {
		return Status{}, err
	}
	return mapTSNetStatus(status), nil
}

func (n *tsnetNode) Up(ctx context.Context) (Status, error) {
	if n.client == nil {
		return Status{}, errors.New("tsnet node is not started")
	}
	status, err := n.server.Up(ctx)
	if err != nil {
		return Status{}, err
	}
	mapped := mapTSNetStatus(status)
	if err := validateHTTPSReadiness(mapped); err != nil {
		return Status{}, err
	}
	return mapped, nil
}

func validateHTTPSReadiness(status Status) error {
	if status.MagicDNSSuffix == "" || status.DNSName == "" {
		return errors.New("tsnet node is not ready for HTTPS")
	}
	for _, domain := range status.CertDomains {
		if strings.EqualFold(strings.TrimSuffix(domain, "."), strings.TrimSuffix(status.DNSName, ".")) {
			return nil
		}
	}
	return errors.New("tsnet node has no HTTPS certificate domain")
}

func mapTSNetStatus(status *ipnstate.Status) Status {
	mapped := Status{
		BackendState: status.BackendState,
		CertDomains:  append([]string(nil), status.CertDomains...),
		Addresses:    make([]string, 0, len(status.TailscaleIPs)),
	}
	if status.CurrentTailnet != nil {
		mapped.TailnetName = status.CurrentTailnet.Name
		mapped.MagicDNSSuffix = status.CurrentTailnet.MagicDNSSuffix
	}
	for _, address := range status.TailscaleIPs {
		mapped.Addresses = append(mapped.Addresses, address.String())
	}
	if status.Self != nil {
		mapped.StableNodeID = string(status.Self.ID)
		mapped.DNSName = status.Self.DNSName
		mapped.FunnelPermitted = ipn.CheckFunnelAccess(443, status.Self) == nil
	}
	return mapped
}

func (n *tsnetNode) Watch(ctx context.Context) (Watcher, error) {
	if n.client == nil {
		return nil, errors.New("tsnet node is not started")
	}
	watcher, err := n.client.WatchIPNBus(ctx, ipn.NotifyInitialState)
	if err != nil {
		return nil, err
	}
	return &tsnetWatcher{watcher: watcher}, nil
}

func (n *tsnetNode) StartLoginInteractive(ctx context.Context) error {
	if n.client == nil {
		return errors.New("tsnet node is not started")
	}
	return n.client.StartLoginInteractive(ctx)
}

func (n *tsnetNode) Listen(network, address string) (net.Listener, error) {
	return n.server.Listen(network, address)
}

// ListenFunnel opens the listener beside the private one, which FunnelOnly
// makes possible on the same port.
func (n *tsnetNode) ListenFunnel(ctx context.Context) (net.Listener, error) {
	if n.client == nil {
		return nil, errors.New("tsnet node is not started")
	}
	return n.funnel.listen(ctx, func() (net.Listener, error) {
		listener, err := n.server.ListenFunnel("tcp", ":443", tsnet.FunnelOnly())
		if err != nil {
			// tsnet can fail after allowing Funnel in the serve config, which
			// holds nothing else of Portico's.
			resetContext, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			return nil, errors.Join(err, n.client.SetServeConfig(resetContext, new(ipn.ServeConfig)))
		}
		return listener, nil
	})
}

// funnelAttempt bounds a tsnet listen, which takes no context. Only one may be
// pending, since cleaning up a late one would undo a newer one.
type funnelAttempt struct{ pending atomic.Bool }

func (a *funnelAttempt) listen(ctx context.Context, open func() (net.Listener, error)) (net.Listener, error) {
	if !a.pending.CompareAndSwap(false, true) {
		return nil, errors.New("a Funnel attempt is still pending")
	}
	type result struct {
		listener net.Listener
		err      error
	}
	done := make(chan result)
	go func() {
		listener, err := open()
		select {
		case done <- result{listener, err}:
		case <-ctx.Done():
			if err == nil {
				_ = listener.Close()
			}
			a.pending.Store(false)
		}
	}()
	select {
	case res := <-done:
		a.pending.Store(false)
		return res.listener, res.err
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (n *tsnetNode) TLSConfig() *tls.Config {
	if n.client == nil {
		return nil
	}
	return &tls.Config{GetCertificate: n.client.GetCertificate}
}

func (n *tsnetNode) Close() error { return n.server.Close() }

type tsnetWatcher struct {
	watcher *local.IPNBusWatcher
}

func (w *tsnetWatcher) Next() (Notification, error) {
	notification, err := w.watcher.Next()
	if err != nil {
		return Notification{}, err
	}
	var authURL string
	if notification.BrowseToURL != nil {
		authURL = *notification.BrowseToURL
	}
	return Notification{AuthURL: authURL}, nil
}

func (w *tsnetWatcher) Close() error { return w.watcher.Close() }
