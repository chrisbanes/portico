package portal

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func TestLoopbackProxyPreservesPublicPathAndQuery(t *testing.T) {
	localApp := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		writer.Header().Set("X-Local-App-Host", request.Host)
		_, _ = io.WriteString(writer, request.URL.RequestURI())
	}))
	defer localApp.Close()
	port, portText := localAppPort(t, localApp.URL)
	proxy, err := newLoopbackProxy(port)
	if err != nil {
		t.Fatalf("newLoopbackProxy: %v", err)
	}

	request := httptest.NewRequest(http.MethodGet, "https://portal.example.ts.net/path/to/app?hello=world", nil)
	response := httptest.NewRecorder()
	proxy.ServeHTTP(response, request)

	if response.Code != http.StatusOK || response.Body.String() != "/path/to/app?hello=world" {
		t.Fatalf("response = (%d, %q), want proxied public path and query", response.Code, response.Body.String())
	}
	wantAuthority := "127.0.0.1:" + portText
	if response.Header().Get("X-Local-App-Host") != wantAuthority {
		t.Fatalf("Local App Host = %q, want %q", response.Header().Get("X-Local-App-Host"), wantAuthority)
	}
}

func TestTrackedHandlerRetiresOnlyDrainedGeneration(t *testing.T) {
	oldEntered := make(chan struct{})
	releaseOld := make(chan struct{})
	oldClosed := make(chan struct{}, 1)
	old := &closeTrackingHandler{
		serve: func(writer http.ResponseWriter, _ *http.Request) {
			close(oldEntered)
			<-releaseOld
			_, _ = io.WriteString(writer, "old")
		},
		closed: oldClosed,
	}
	new := &closeTrackingHandler{serve: func(writer http.ResponseWriter, _ *http.Request) {
		_, _ = io.WriteString(writer, "new")
	}}
	handler := newTrackedHandler(old)

	oldResponse := httptest.NewRecorder()
	oldDone := make(chan struct{})
	go func() {
		handler.ServeHTTP(oldResponse, httptest.NewRequest(http.MethodGet, "/", nil))
		close(oldDone)
	}()
	<-oldEntered
	handler.replace(new)
	newResponse := httptest.NewRecorder()
	handler.ServeHTTP(newResponse, httptest.NewRequest(http.MethodGet, "/", nil))
	if body := newResponse.Body.String(); body != "new" {
		t.Fatalf("new generation response = %q, want new", body)
	}
	select {
	case <-oldClosed:
		t.Fatal("old generation closed idle connections before accepted work drained")
	default:
	}

	close(releaseOld)
	<-oldDone
	select {
	case <-oldClosed:
	case <-time.After(time.Second):
		t.Fatal("old generation did not close idle connections after draining")
	}
	if body := oldResponse.Body.String(); body != "old" {
		t.Fatalf("old generation response = %q, want old", body)
	}
}

func TestProxyServerUsesInboundTimeouts(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	proxy := startProxyServer(context.Background(), listener, http.NotFoundHandler(), nil)
	t.Cleanup(func() { _ = proxy.close(context.Background()) })

	if proxy.server.ReadHeaderTimeout != 10*time.Second {
		t.Fatalf("ReadHeaderTimeout = %v, want 10s", proxy.server.ReadHeaderTimeout)
	}
	if proxy.server.IdleTimeout != 60*time.Second {
		t.Fatalf("IdleTimeout = %v, want 60s", proxy.server.IdleTimeout)
	}
	if proxy.server.ReadTimeout != 0 || proxy.server.WriteTimeout != 0 {
		t.Fatalf("request timeouts = (%v, %v), want unset", proxy.server.ReadTimeout, proxy.server.WriteTimeout)
	}
}

func TestProxyServerRejectsSlowHeaders(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	proxy := startProxyServerWithTimeouts(
		context.Background(),
		listener,
		http.NotFoundHandler(),
		nil,
		proxyServerTimeouts{readHeader: 20 * time.Millisecond, idle: time.Second},
	)
	t.Cleanup(func() { _ = proxy.close(context.Background()) })

	connection, err := net.Dial("tcp", listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer connection.Close()
	if _, err := io.WriteString(connection, "GET / HTTP/1.1\r\nHost: portal.example.ts.net\r\n"); err != nil {
		t.Fatal(err)
	}
	if err := connection.SetReadDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	if _, err := io.ReadAll(connection); err != nil {
		t.Fatalf("slow header connection did not close: %v", err)
	}
}

func TestProxyServerClosesIdleKeepAlive(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	proxy := startProxyServerWithTimeouts(
		context.Background(),
		listener,
		http.NotFoundHandler(),
		nil,
		proxyServerTimeouts{readHeader: time.Second, idle: 20 * time.Millisecond},
	)
	t.Cleanup(func() { _ = proxy.close(context.Background()) })

	connection, err := net.Dial("tcp", listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer connection.Close()
	request, err := http.NewRequest(http.MethodGet, "http://portal.example.ts.net/", nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := io.WriteString(connection, "GET / HTTP/1.1\r\nHost: portal.example.ts.net\r\n\r\n"); err != nil {
		t.Fatal(err)
	}
	reader := bufio.NewReader(connection)
	response, err := http.ReadResponse(reader, request)
	if err != nil {
		t.Fatal(err)
	}
	_ = response.Body.Close()
	if err := connection.SetReadDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	if _, err := reader.ReadByte(); !errors.Is(err, io.EOF) {
		t.Fatalf("idle keep-alive read = %v, want EOF", err)
	}
}

type closeTrackingHandler struct {
	serve  func(http.ResponseWriter, *http.Request)
	closed chan struct{}
}

func (h *closeTrackingHandler) ServeHTTP(writer http.ResponseWriter, request *http.Request) {
	h.serve(writer, request)
}

func (h *closeTrackingHandler) CloseIdleConnections() {
	if h.closed != nil {
		h.closed <- struct{}{}
	}
}

type lateCloseTrackingConn struct {
	net.Conn
	closed chan<- struct{}
	once   sync.Once
}

func (c *lateCloseTrackingConn) Close() error {
	c.once.Do(func() { close(c.closed) })
	return c.Conn.Close()
}

func TestRemoteAppHTTPProxyUsesConfiguredAuthority(t *testing.T) {
	remote := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		writer.Header().Set("X-Remote-Host", request.Host)
		_, _ = io.WriteString(writer, request.URL.RequestURI())
	}))
	defer remote.Close()
	_, port, err := net.SplitHostPort(strings.TrimPrefix(remote.URL, "http://"))
	if err != nil {
		t.Fatal(err)
	}
	target := &url.URL{Scheme: "http", Host: "app.example.com:" + port}
	transport := &http.Transport{DialContext: func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, strings.TrimPrefix(remote.URL, "http://"))
	}}
	proxy := newRemoteProxy(target, transport)
	response := httptest.NewRecorder()
	proxy.ServeHTTP(response, httptest.NewRequest(http.MethodGet, "https://portal.example.ts.net/path?ok=yes", nil))
	if response.Code != http.StatusOK || response.Body.String() != "/path?ok=yes" {
		t.Fatalf("response = (%d, %q), want proxied Remote App response", response.Code, response.Body.String())
	}
	if got := response.Header().Get("X-Remote-Host"); got != "app.example.com:"+port {
		t.Fatalf("Remote App authority = %q, want %q", got, "app.example.com:"+port)
	}
}

func TestRemoteAppHTTPProxyCanonicalizesForwardingHeaders(t *testing.T) {
	received := make(chan *http.Request, 1)
	remote := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		received <- request.Clone(request.Context())
		writer.WriteHeader(http.StatusNoContent)
	}))
	defer remote.Close()
	_, port, err := net.SplitHostPort(strings.TrimPrefix(remote.URL, "http://"))
	if err != nil {
		t.Fatal(err)
	}
	transport := &http.Transport{DialContext: func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, strings.TrimPrefix(remote.URL, "http://"))
	}}
	proxy := newRemoteProxy(&url.URL{Scheme: "http", Host: "app.example.com:" + port}, transport)
	request := httptest.NewRequest(http.MethodGet, "https://portal.example.ts.net/app", nil)
	request.RemoteAddr = "100.64.0.7:54321"
	request.Header.Set("Forwarded", "for=attacker;host=attacker.example;proto=http")
	request.Header.Set("X-Forwarded-For", "192.0.2.1")
	request.Header.Set("X-Forwarded-Host", "attacker.example")
	request.Header.Set("X-Forwarded-Proto", "http")
	proxy.ServeHTTP(httptest.NewRecorder(), request)

	got := <-received
	if got.Host != "app.example.com:"+port {
		t.Fatalf("Remote App Host = %q, want configured authority", got.Host)
	}
	if forwarded := got.Header.Get("Forwarded"); forwarded != "" {
		t.Fatalf("Forwarded = %q, want removed", forwarded)
	}
	if got := got.Header.Values("X-Forwarded-For"); len(got) != 1 || got[0] != "100.64.0.7" {
		t.Fatalf("X-Forwarded-For = %q, want actual client address", got)
	}
	if got := got.Header.Values("X-Forwarded-Host"); len(got) != 1 || got[0] != "portal.example.ts.net" {
		t.Fatalf("X-Forwarded-Host = %q, want public Portal host", got)
	}
	if got := got.Header.Values("X-Forwarded-Proto"); len(got) != 1 || got[0] != "https" {
		t.Fatalf("X-Forwarded-Proto = %q, want HTTPS", got)
	}
}

func TestRemoteAppHTTPSProxyUsesTrustedTestTransport(t *testing.T) {
	remote := httptest.NewTLSServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		_, _ = io.WriteString(writer, "trusted TLS")
	}))
	defer remote.Close()
	_, port, err := net.SplitHostPort(strings.TrimPrefix(remote.URL, "https://"))
	if err != nil {
		t.Fatal(err)
	}
	transport := remote.Client().Transport.(*http.Transport).Clone()
	transport.DialContext = func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, strings.TrimPrefix(remote.URL, "https://"))
	}
	proxy := newRemoteProxy(&url.URL{Scheme: "https", Host: "example.com:" + port}, transport)
	response := httptest.NewRecorder()
	proxy.ServeHTTP(response, httptest.NewRequest(http.MethodGet, "https://portal.example.ts.net/", nil))
	if response.Code != http.StatusOK || response.Body.String() != "trusted TLS" {
		t.Fatalf("response = (%d, %q), want trusted HTTPS Remote App", response.Code, response.Body.String())
	}
}

func TestRemoteAppHTTPSProxyCanonicalizesForwardingHeaders(t *testing.T) {
	received := make(chan *http.Request, 1)
	remote := httptest.NewTLSServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		received <- request.Clone(request.Context())
		writer.WriteHeader(http.StatusNoContent)
	}))
	defer remote.Close()
	_, port, err := net.SplitHostPort(strings.TrimPrefix(remote.URL, "https://"))
	if err != nil {
		t.Fatal(err)
	}
	transport := remote.Client().Transport.(*http.Transport).Clone()
	transport.DialContext = func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, strings.TrimPrefix(remote.URL, "https://"))
	}
	proxy := newRemoteProxy(&url.URL{Scheme: "https", Host: "app.example.com:" + port}, transport)
	request := httptest.NewRequest(http.MethodGet, "https://portal.example.ts.net/app", nil)
	request.RemoteAddr = "100.64.0.7:54321"
	request.Header.Set("Forwarded", "for=attacker;host=attacker.example;proto=http")
	request.Header.Set("X-Forwarded-For", "192.0.2.1")
	request.Header.Set("X-Forwarded-Host", "attacker.example")
	request.Header.Set("X-Forwarded-Proto", "http")
	proxy.ServeHTTP(httptest.NewRecorder(), request)

	got := <-received
	if got.Host != "app.example.com:"+port {
		t.Fatalf("Remote App Host = %q, want configured authority", got.Host)
	}
	if got.Header.Get("Forwarded") != "" || got.Header.Get("X-Forwarded-For") != "100.64.0.7" ||
		got.Header.Get("X-Forwarded-Host") != "portal.example.ts.net" || got.Header.Get("X-Forwarded-Proto") != "https" {
		t.Fatalf("forwarding headers = %#v, want canonical HTTPS values", got.Header)
	}
}

func TestRemoteAppProxyReturnsOnlyGenericBadGatewayForDestinationFailures(t *testing.T) {
	const providerSecret = "provider-error-do-not-expose"
	for _, test := range []struct {
		name      string
		newTarget func(*testing.T) (*url.URL, http.RoundTripper)
	}{
		{
			name: "DNS",
			newTarget: func(*testing.T) (*url.URL, http.RoundTripper) {
				transport := &http.Transport{
					DialContext: safeRemoteDialer(func(context.Context, string, string) ([]netip.Addr, error) {
						return nil, errors.New("DNS: " + providerSecret)
					}),
				}
				return &url.URL{Scheme: "https", Host: "app.example.com:443"}, transport
			},
		},
		{
			name: "connection",
			newTarget: func(*testing.T) (*url.URL, http.RoundTripper) {
				transport := &http.Transport{DialContext: func(context.Context, string, string) (net.Conn, error) {
					return nil, errors.New("connection: " + providerSecret)
				}}
				return &url.URL{Scheme: "https", Host: "app.example.com:443"}, transport
			},
		},
		{
			name: "TLS",
			newTarget: func(t *testing.T) (*url.URL, http.RoundTripper) {
				remote := httptest.NewTLSServer(http.NotFoundHandler())
				t.Cleanup(remote.Close)
				target, err := url.Parse(remote.URL)
				if err != nil {
					t.Fatal(err)
				}
				return target, http.DefaultTransport.(*http.Transport).Clone()
			},
		},
		{
			name: "response",
			newTarget: func(*testing.T) (*url.URL, http.RoundTripper) {
				return &url.URL{Scheme: "https", Host: "app.example.com:443"}, responseFailureRoundTripper{
					err: errors.New("response: " + providerSecret),
				}
			},
		},
	} {
		t.Run(test.name, func(t *testing.T) {
			target, transport := test.newTarget(t)
			assertRemoteAppFailureIsRedacted(t, newRemoteProxy(target, transport), providerSecret)
		})
	}
}

func assertRemoteAppFailureIsRedacted(t *testing.T, proxy http.Handler, providerSecret string) {
	t.Helper()
	const requestSecret = "request-body-do-not-log"
	var logs lockedBuffer
	previousWriter := log.Writer()
	previousFlags := log.Flags()
	previousPrefix := log.Prefix()
	log.SetOutput(&logs)
	log.SetFlags(0)
	log.SetPrefix("")
	t.Cleanup(func() {
		log.SetOutput(previousWriter)
		log.SetFlags(previousFlags)
		log.SetPrefix(previousPrefix)
	})

	request := httptest.NewRequest(http.MethodPost, "https://portal.example.ts.net/", strings.NewReader(requestSecret))
	request.Header.Set("Authorization", "Bearer "+requestSecret)
	response := httptest.NewRecorder()
	proxy.ServeHTTP(response, request)
	if response.Code != http.StatusBadGateway || response.Body.String() != "Bad Gateway\n" {
		t.Fatalf("response = (%d, %q), want generic bad gateway", response.Code, response.Body.String())
	}
	for _, secret := range []string{providerSecret, requestSecret} {
		if strings.Contains(response.Body.String(), secret) || strings.Contains(logs.String(), secret) {
			t.Fatalf("secret %q leaked", secret)
		}
	}
}

type lockedBuffer struct {
	mu     sync.Mutex
	buffer bytes.Buffer
}

func (b *lockedBuffer) Write(data []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buffer.Write(data)
}

func (b *lockedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buffer.String()
}

func TestRemoteAppProxyStreamsImmediately(t *testing.T) {
	for _, useTLS := range []bool{false, true} {
		t.Run(strconv.FormatBool(useTLS), func(t *testing.T) {
			release := make(chan struct{})
			remote := startRemoteAppServer(t, useTLS, http.HandlerFunc(func(writer http.ResponseWriter, _ *http.Request) {
				const firstWrite = "first chunk\n"
				writer.Header().Set("Content-Length", strconv.Itoa(len(firstWrite)+len("finished\n")))
				_, _ = io.WriteString(writer, firstWrite)
				writer.(http.Flusher).Flush()
				<-release
				_, _ = io.WriteString(writer, "finished\n")
			}))
			proxy := newTestRemoteProxyServer(t, remote)

			response, err := (&http.Client{Timeout: 2 * time.Second}).Get(proxy.URL)
			if err != nil {
				close(release)
				t.Fatal(err)
			}
			defer response.Body.Close()
			delivered := make([]byte, len("first chunk\n"))
			if _, err := io.ReadFull(response.Body, delivered); err != nil {
				close(release)
				t.Fatal(err)
			}
			if string(delivered) != "first chunk\n" {
				close(release)
				t.Fatalf("first delivery = %q, want response before Remote App completion", delivered)
			}
			close(release)
		})
	}
}

func TestRemoteAppProxyFlushesSSEImmediately(t *testing.T) {
	for _, useTLS := range []bool{false, true} {
		t.Run(strconv.FormatBool(useTLS), func(t *testing.T) {
			release := make(chan struct{})
			remote := startRemoteAppServer(t, useTLS, http.HandlerFunc(func(writer http.ResponseWriter, _ *http.Request) {
				writer.Header().Set("Content-Type", "text/event-stream")
				_, _ = io.WriteString(writer, "data: first\n\n")
				writer.(http.Flusher).Flush()
				<-release
			}))
			proxy := newTestRemoteProxyServer(t, remote)

			response, err := (&http.Client{Timeout: 2 * time.Second}).Get(proxy.URL)
			if err != nil {
				close(release)
				t.Fatal(err)
			}
			defer response.Body.Close()
			delivered := make([]byte, len("data: first\n\n"))
			if _, err := io.ReadFull(response.Body, delivered); err != nil {
				close(release)
				t.Fatal(err)
			}
			if string(delivered) != "data: first\n\n" {
				close(release)
				t.Fatalf("first delivery = %q, want SSE event before Remote App completion", delivered)
			}
			close(release)
		})
	}
}

func TestRemoteAppProxyProxiesWebSocketBidirectionally(t *testing.T) {
	for _, useTLS := range []bool{false, true} {
		t.Run(strconv.FormatBool(useTLS), func(t *testing.T) {
			remote := startRemoteAppServer(t, useTLS, http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
				connection, err := websocket.Accept(writer, request, nil)
				if err != nil {
					return
				}
				defer connection.CloseNow()
				messageType, message, err := connection.Read(request.Context())
				if err != nil {
					return
				}
				_ = connection.Write(request.Context(), messageType, append([]byte("app-to-client:"), message...))
			}))
			proxy := newTestRemoteProxyServer(t, remote)

			ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			defer cancel()
			connection, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(proxy.URL, "http"), nil)
			if err != nil {
				t.Fatal(err)
			}
			defer connection.CloseNow()
			if err := connection.Write(ctx, websocket.MessageText, []byte("client-to-app")); err != nil {
				t.Fatal(err)
			}
			messageType, message, err := connection.Read(ctx)
			if err != nil || messageType != websocket.MessageText || string(message) != "app-to-client:client-to-app" {
				t.Fatalf("WebSocket response = (%v, %q, %v), want bidirectional Remote App message", messageType, message, err)
			}
		})
	}
}

func TestRemoteAppProxyPropagatesCancellation(t *testing.T) {
	for _, useTLS := range []bool{false, true} {
		t.Run(strconv.FormatBool(useTLS), func(t *testing.T) {
			requestEntered := make(chan struct{})
			requestCanceled := make(chan struct{})
			remote := startRemoteAppServer(t, useTLS, http.HandlerFunc(func(_ http.ResponseWriter, request *http.Request) {
				close(requestEntered)
				<-request.Context().Done()
				close(requestCanceled)
			}))
			proxy := newTestRemoteProxyServer(t, remote)

			ctx, cancel := context.WithCancel(context.Background())
			request, err := http.NewRequestWithContext(ctx, http.MethodGet, proxy.URL, nil)
			if err != nil {
				t.Fatal(err)
			}
			requestDone := make(chan error, 1)
			go func() {
				response, err := http.DefaultClient.Do(request)
				if response != nil {
					_ = response.Body.Close()
				}
				requestDone <- err
			}()
			select {
			case <-requestEntered:
			case <-time.After(2 * time.Second):
				t.Fatal("Remote App request did not start")
			}
			cancel()
			select {
			case <-requestCanceled:
			case <-time.After(2 * time.Second):
				t.Fatal("client cancellation did not reach Remote App")
			}
			select {
			case err := <-requestDone:
				if err == nil {
					t.Fatal("client request completed without cancellation error")
				}
			case <-time.After(2 * time.Second):
				t.Fatal("client request did not finish after cancellation")
			}
		})
	}
}

func TestRemoteAppTransportCancelsResolverWithTailnetRequest(t *testing.T) {
	resolverEntered := make(chan struct{})
	resolverCanceled := make(chan struct{})
	transport := newRemoteAppTransport(remoteTransportDependencies{
		resolve: func(ctx context.Context, network, host string) ([]netip.Addr, error) {
			close(resolverEntered)
			<-ctx.Done()
			close(resolverCanceled)
			return nil, ctx.Err()
		},
		dial: func(context.Context, string, string) (net.Conn, error) {
			t.Fatal("dial called after blocking resolver")
			return nil, nil
		},
		setupTimeout: 10 * time.Second,
	})
	proxy := httptest.NewServer(newRemoteProxy(&url.URL{Scheme: "http", Host: "app.example.com:443"}, transport))
	t.Cleanup(proxy.Close)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, proxy.URL, nil)
	if err != nil {
		t.Fatal(err)
	}
	requestDone := make(chan error, 1)
	go func() {
		response, err := http.DefaultClient.Do(request)
		if response != nil {
			_ = response.Body.Close()
		}
		requestDone <- err
	}()
	select {
	case <-resolverEntered:
	case <-time.After(time.Second):
		t.Fatal("resolver did not start")
	}
	cancel()
	select {
	case <-resolverCanceled:
	case <-time.After(time.Second):
		t.Fatal("tailnet cancellation did not reach resolver")
	}
	select {
	case err := <-requestDone:
		if err == nil {
			t.Fatal("request completed without cancellation error")
		}
	case <-time.After(time.Second):
		t.Fatal("client request did not finish after cancellation")
	}
}

func TestRemoteAppTransportNoBridgeDoesNotCancelResolver(t *testing.T) {
	resolverEntered := make(chan struct{})
	resolverCanceled := make(chan struct{})
	releaseResolver := make(chan struct{})
	transport := newRemoteAppTransport(remoteTransportDependencies{
		resolve: func(ctx context.Context, network, host string) ([]netip.Addr, error) {
			close(resolverEntered)
			select {
			case <-ctx.Done():
				close(resolverCanceled)
				return nil, ctx.Err()
			case <-releaseResolver:
				return nil, errors.New("released no-bridge resolver")
			}
		},
	})
	proxy := httptest.NewServer(&httputil.ReverseProxy{
		Transport: transport,
		Rewrite: func(request *httputil.ProxyRequest) {
			request.SetURL(&url.URL{Scheme: "http", Host: "app.example.com:443"})
		},
		ErrorLog: log.New(io.Discard, "", 0),
	})
	t.Cleanup(proxy.Close)

	ctx, cancel := context.WithCancel(context.Background())
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, proxy.URL, nil)
	if err != nil {
		t.Fatal(err)
	}
	requestDone := make(chan error, 1)
	go func() {
		response, err := http.DefaultClient.Do(request)
		if response != nil {
			_ = response.Body.Close()
		}
		requestDone <- err
	}()
	select {
	case <-resolverEntered:
	case <-time.After(time.Second):
		t.Fatal("resolver did not start")
	}
	cancel()
	select {
	case <-resolverCanceled:
		t.Fatal("detached transport context unexpectedly canceled resolver")
	case <-time.After(100 * time.Millisecond):
	}
	close(releaseResolver)
	select {
	case err := <-requestDone:
		if err == nil {
			t.Fatal("request completed without cancellation error")
		}
	case <-time.After(time.Second):
		t.Fatal("client request did not finish after cancellation")
	}
}

func TestRemoteAppTransportCancelsDialWithTailnetRequest(t *testing.T) {
	dialEntered := make(chan struct{})
	dialCanceled := make(chan struct{})
	transport := newRemoteAppTransport(remoteTransportDependencies{
		resolve: func(context.Context, string, string) ([]netip.Addr, error) {
			return []netip.Addr{netip.MustParseAddr("192.0.2.1")}, nil
		},
		dial: func(ctx context.Context, network, address string) (net.Conn, error) {
			close(dialEntered)
			<-ctx.Done()
			close(dialCanceled)
			return nil, ctx.Err()
		},
		setupTimeout: 10 * time.Second,
	})
	proxy := httptest.NewServer(newRemoteProxy(&url.URL{Scheme: "http", Host: "app.example.com:443"}, transport))
	t.Cleanup(proxy.Close)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, proxy.URL, nil)
	if err != nil {
		t.Fatal(err)
	}
	requestDone := make(chan error, 1)
	go func() {
		response, err := http.DefaultClient.Do(request)
		if response != nil {
			_ = response.Body.Close()
		}
		requestDone <- err
	}()
	select {
	case <-dialEntered:
	case <-time.After(time.Second):
		t.Fatal("dial did not start")
	}
	cancel()
	select {
	case <-dialCanceled:
	case <-time.After(time.Second):
		t.Fatal("tailnet cancellation did not reach dial")
	}
	select {
	case err := <-requestDone:
		if err == nil {
			t.Fatal("request completed without cancellation error")
		}
	case <-time.After(time.Second):
		t.Fatal("client request did not finish after cancellation")
	}
}

func TestRemoteAppTransportClosesLateDialSuccess(t *testing.T) {
	dialEntered := make(chan struct{})
	lateConnectionClosed := make(chan struct{})
	peerConnections := make(chan net.Conn, 1)
	transport := newRemoteAppTransport(remoteTransportDependencies{
		resolve: func(context.Context, string, string) ([]netip.Addr, error) {
			return []netip.Addr{netip.MustParseAddr("192.0.2.1"), netip.MustParseAddr("192.0.2.2")}, nil
		},
		dial: func(ctx context.Context, network, address string) (net.Conn, error) {
			close(dialEntered)
			<-ctx.Done()
			peer, connection := net.Pipe()
			peerConnections <- peer
			return &lateCloseTrackingConn{Conn: connection, closed: lateConnectionClosed}, nil
		},
		setupTimeout: 10 * time.Second,
	})
	proxy := httptest.NewServer(newRemoteProxy(&url.URL{Scheme: "http", Host: "app.example.com:443"}, transport))
	t.Cleanup(proxy.Close)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, proxy.URL, nil)
	if err != nil {
		t.Fatal(err)
	}
	requestDone := make(chan error, 1)
	go func() {
		response, err := http.DefaultClient.Do(request)
		if response != nil {
			_ = response.Body.Close()
		}
		requestDone <- err
	}()
	select {
	case <-dialEntered:
	case <-time.After(time.Second):
		t.Fatal("dial did not start")
	}
	cancel()
	var peer net.Conn
	select {
	case peer = <-peerConnections:
		defer peer.Close()
	case <-time.After(time.Second):
		t.Fatal("canceled dial did not return a late connection")
	}
	select {
	case <-lateConnectionClosed:
	case <-time.After(time.Second):
		t.Fatal("late successful dial connection was not closed")
	}
	select {
	case err := <-requestDone:
		if err == nil {
			t.Fatal("request completed without cancellation error")
		}
	case <-time.After(time.Second):
		t.Fatal("client request did not finish after cancellation")
	}
}

func TestRemoteAppTransportCancelsTLSWithTailnetRequest(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = listener.Close() })
	accepted := make(chan net.Conn, 1)
	go func() {
		connection, err := listener.Accept()
		if err == nil {
			accepted <- connection
		}
	}()

	transport := newRemoteAppTransport(remoteTransportDependencies{
		resolve: func(context.Context, string, string) ([]netip.Addr, error) {
			return []netip.Addr{netip.MustParseAddr("192.0.2.1")}, nil
		},
		dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, network, listener.Addr().String())
		},
		setupTimeout:        10 * time.Second,
		tlsHandshakeTimeout: 10 * time.Second,
	})
	proxy := httptest.NewServer(newRemoteProxy(&url.URL{Scheme: "https", Host: "app.example.com:443"}, transport))
	t.Cleanup(proxy.Close)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, proxy.URL, nil)
	if err != nil {
		t.Fatal(err)
	}
	requestDone := make(chan error, 1)
	go func() {
		response, err := http.DefaultClient.Do(request)
		if response != nil {
			_ = response.Body.Close()
		}
		requestDone <- err
	}()
	var peer net.Conn
	select {
	case peer = <-accepted:
	case <-time.After(time.Second):
		t.Fatal("TLS peer did not accept a connection")
	}
	defer peer.Close()

	cancel()
	if err := peer.SetReadDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	if _, err := io.ReadAll(peer); err != nil {
		t.Fatalf("TLS peer remained open after tailnet cancellation: %v", err)
	}
	select {
	case err := <-requestDone:
		if err == nil {
			t.Fatal("request completed without cancellation error")
		}
	case <-time.After(time.Second):
		t.Fatal("client request did not finish after cancellation")
	}
}

func TestRemoteAppTransportCancelsTLSWithTransportContext(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = listener.Close() })
	accepted := make(chan net.Conn, 1)
	go func() {
		connection, err := listener.Accept()
		if err == nil {
			accepted <- connection
		}
	}()
	transport := newRemoteAppTransport(remoteTransportDependencies{
		resolve: func(context.Context, string, string) ([]netip.Addr, error) {
			return []netip.Addr{netip.MustParseAddr("192.0.2.1")}, nil
		},
		dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, network, listener.Addr().String())
		},
	})
	ctx, cancel := context.WithCancel(context.Background())
	result := make(chan error, 1)
	go func() {
		connection, err := transport.ordinary.DialTLSContext(ctx, "tcp", "app.example.com:443")
		if connection != nil {
			_ = connection.Close()
		}
		result <- err
	}()
	var peer net.Conn
	select {
	case peer = <-accepted:
	case <-time.After(time.Second):
		t.Fatal("TLS peer did not accept a connection")
	}
	defer peer.Close()
	cancel()
	if err := peer.SetReadDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	if _, err := io.ReadAll(peer); err != nil {
		t.Fatalf("TLS peer remained open after transport cancellation: %v", err)
	}
	select {
	case err := <-result:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("TLS dial = %v, want transport context cancellation", err)
		}
	case <-time.After(time.Second):
		t.Fatal("TLS dial did not finish after transport cancellation")
	}
}

func TestRemoteAppTransportBoundsTLSAndHeaders(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = listener.Close() })
	accepted := make(chan net.Conn, 1)
	go func() {
		connection, err := listener.Accept()
		if err == nil {
			accepted <- connection
		}
	}()

	transport := newRemoteAppTransport(remoteTransportDependencies{
		resolve: func(context.Context, string, string) ([]netip.Addr, error) {
			return []netip.Addr{netip.MustParseAddr("192.0.2.1")}, nil
		},
		dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, network, listener.Addr().String())
		},
		setupTimeout:        time.Second,
		tlsHandshakeTimeout: 20 * time.Millisecond,
	})
	proxy := httptest.NewServer(newRemoteProxy(&url.URL{Scheme: "https", Host: "app.example.com:443"}, transport))
	t.Cleanup(proxy.Close)

	requestDone := make(chan struct{})
	go func() {
		response, _ := http.Get(proxy.URL)
		if response != nil {
			_ = response.Body.Close()
		}
		close(requestDone)
	}()
	var peer net.Conn
	select {
	case peer = <-accepted:
	case <-time.After(time.Second):
		t.Fatal("TLS peer did not accept a connection")
	}
	defer peer.Close()
	if err := peer.SetReadDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	if _, err := io.ReadAll(peer); err != nil {
		t.Fatalf("TLS peer remained open past handshake deadline: %v", err)
	}
	select {
	case <-requestDone:
	case <-time.After(time.Second):
		t.Fatal("proxy did not finish after TLS handshake deadline")
	}

	headerEntered := make(chan struct{})
	headerCanceled := make(chan struct{})
	remote := httptest.NewServer(http.HandlerFunc(func(_ http.ResponseWriter, request *http.Request) {
		close(headerEntered)
		<-request.Context().Done()
		close(headerCanceled)
	}))
	t.Cleanup(remote.Close)
	remoteURL, err := url.Parse(remote.URL)
	if err != nil {
		t.Fatal(err)
	}
	_, port, err := net.SplitHostPort(remoteURL.Host)
	if err != nil {
		t.Fatal(err)
	}
	headerTransport := newRemoteAppTransport(remoteTransportDependencies{
		resolve: func(context.Context, string, string) ([]netip.Addr, error) {
			return []netip.Addr{netip.MustParseAddr("192.0.2.1")}, nil
		},
		dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, network, remoteURL.Host)
		},
		responseHeaderTimeout: 20 * time.Millisecond,
	})
	headerProxy := httptest.NewServer(newRemoteProxy(&url.URL{Scheme: "http", Host: "app.example.com:" + port}, headerTransport))
	t.Cleanup(headerProxy.Close)
	response, err := http.Get(headerProxy.URL)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusBadGateway {
		t.Fatalf("header-stalled response = %d, want %d", response.StatusCode, http.StatusBadGateway)
	}
	select {
	case <-headerEntered:
	case <-time.After(time.Second):
		t.Fatal("header-stalled Remote App request did not start")
	}
	select {
	case <-headerCanceled:
	case <-time.After(time.Second):
		t.Fatal("response-header timeout did not cancel the Remote App request")
	}
}

func TestRemoteAppTransportUsesHTTP2ALPN(t *testing.T) {
	protocol := make(chan int, 1)
	remote := httptest.NewUnstartedServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		protocol <- request.ProtoMajor
		_, _ = io.WriteString(writer, "h2")
	}))
	remote.EnableHTTP2 = true
	remote.StartTLS()
	t.Cleanup(remote.Close)

	proxy := httptest.NewServer(newRemoteProxy(testRemoteAppTarget(t, remote), testRemoteAppTransport(t, remote)))
	t.Cleanup(proxy.Close)
	response, err := http.Get(proxy.URL)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	if body, err := io.ReadAll(response.Body); err != nil || string(body) != "h2" {
		t.Fatalf("response = (%q, %v), want HTTP/2 response", body, err)
	}
	select {
	case got := <-protocol:
		if got != 2 {
			t.Fatalf("Remote App protocol = HTTP/%d, want HTTP/2", got)
		}
	case <-time.After(time.Second):
		t.Fatal("Remote App did not receive request")
	}
}

func TestRemoteAppTransportPreservesArbitraryHTTP1UpgradeAgainstWarmHTTP2Origin(t *testing.T) {
	requests := make(chan *http.Request, 2)
	remote := httptest.NewUnstartedServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		requests <- request.Clone(request.Context())
		if request.Header.Get("Upgrade") != "portal-test" {
			_, _ = io.WriteString(writer, "ordinary")
			return
		}
		connection, buffer, err := writer.(http.Hijacker).Hijack()
		if err != nil {
			return
		}
		defer connection.Close()
		_, _ = io.WriteString(buffer, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: portal-test\r\n\r\n")
		_ = buffer.Flush()
		message := make([]byte, len("client-to-app"))
		if _, err := io.ReadFull(buffer, message); err == nil {
			_, _ = io.WriteString(buffer, "app-to-client:"+string(message))
			_ = buffer.Flush()
		}
	}))
	remote.EnableHTTP2 = true
	remote.StartTLS()
	t.Cleanup(remote.Close)

	proxy := httptest.NewServer(newRemoteProxy(testRemoteAppTarget(t, remote), testRemoteAppTransport(t, remote)))
	t.Cleanup(proxy.Close)
	response, err := http.Get(proxy.URL)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = io.Copy(io.Discard, response.Body)
	_ = response.Body.Close()
	select {
	case request := <-requests:
		if request.ProtoMajor != 2 {
			t.Fatalf("ordinary Remote App protocol = HTTP/%d, want HTTP/2", request.ProtoMajor)
		}
	case <-time.After(time.Second):
		t.Fatal("ordinary Remote App request did not start")
	}

	connection, err := net.Dial("tcp", strings.TrimPrefix(proxy.URL, "http://"))
	if err != nil {
		t.Fatal(err)
	}
	defer connection.Close()
	if err := connection.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatal(err)
	}
	if _, err := io.WriteString(connection, "GET / HTTP/1.1\r\nHost: portal.example.ts.net\r\nConnection: keep-alive, Upgrade\r\nUpgrade: portal-test\r\n\r\n"); err != nil {
		t.Fatal(err)
	}
	reader := bufio.NewReader(connection)
	upgradeRequest, err := http.NewRequest(http.MethodGet, proxy.URL, nil)
	if err != nil {
		t.Fatal(err)
	}
	upgradeResponse, err := http.ReadResponse(reader, upgradeRequest)
	if err != nil {
		t.Fatal(err)
	}
	defer upgradeResponse.Body.Close()
	if upgradeResponse.StatusCode != http.StatusSwitchingProtocols {
		t.Fatalf("upgrade response = %d, want 101", upgradeResponse.StatusCode)
	}
	if _, err := io.WriteString(connection, "client-to-app"); err != nil {
		t.Fatal(err)
	}
	responseMessage := make([]byte, len("app-to-client:client-to-app"))
	if _, err := io.ReadFull(reader, responseMessage); err != nil || string(responseMessage) != "app-to-client:client-to-app" {
		t.Fatalf("upgrade response = (%q, %v), want bidirectional bytes", responseMessage, err)
	}
	select {
	case request := <-requests:
		if request.ProtoMajor != 1 {
			t.Fatalf("upgrade Remote App protocol = HTTP/%d, want HTTP/1", request.ProtoMajor)
		}
		if !headerHasToken(request.Header.Values("Connection"), "upgrade") || request.Header.Get("Upgrade") != "portal-test" {
			t.Fatalf("upgrade headers = %q / %q, want Connection: Upgrade and Upgrade: portal-test", request.Header.Values("Connection"), request.Header.Get("Upgrade"))
		}
	case <-time.After(time.Second):
		t.Fatal("upgrade Remote App request did not start")
	}
}

func TestRemoteAppTransportKeepsSuccessfulTLSConnectionReusableAfterRequestCancellation(t *testing.T) {
	var newConnections atomic.Int32
	remote := httptest.NewUnstartedServer(http.HandlerFunc(func(writer http.ResponseWriter, _ *http.Request) {
		_, _ = io.WriteString(writer, "ok")
	}))
	remote.Config.ConnState = func(_ net.Conn, state http.ConnState) {
		if state == http.StateNew {
			newConnections.Add(1)
		}
	}
	remote.StartTLS()
	t.Cleanup(remote.Close)
	proxy := httptest.NewServer(newRemoteProxy(testRemoteAppTarget(t, remote), testRemoteAppTransport(t, remote)))
	t.Cleanup(proxy.Close)

	ctx, cancel := context.WithCancel(context.Background())
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, proxy.URL, nil)
	if err != nil {
		t.Fatal(err)
	}
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		t.Fatal(err)
	}
	if body, err := io.ReadAll(response.Body); err != nil || string(body) != "ok" {
		_ = response.Body.Close()
		t.Fatalf("first response = (%q, %v), want ok", body, err)
	}
	_ = response.Body.Close()
	cancel()

	response, err = http.Get(proxy.URL)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	if body, err := io.ReadAll(response.Body); err != nil || string(body) != "ok" {
		t.Fatalf("second response = (%q, %v), want reusable TLS connection", body, err)
	}
	if got := newConnections.Load(); got != 1 {
		t.Fatalf("Remote App TLS connections = %d, want reuse after first request cancellation", got)
	}
}

func TestRemoteAppTransportPreservesHTTP1WebSocketUpgradeAgainstWarmHTTP2Origin(t *testing.T) {
	protocol := make(chan *http.Request, 2)
	remote := httptest.NewUnstartedServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		protocol <- request.Clone(request.Context())
		if !strings.EqualFold(request.Header.Get("Upgrade"), "websocket") {
			_, _ = io.WriteString(writer, "ordinary")
			return
		}
		connection, err := websocket.Accept(writer, request, nil)
		if err != nil {
			return
		}
		defer connection.CloseNow()
		messageType, message, err := connection.Read(request.Context())
		if err == nil {
			_ = connection.Write(request.Context(), messageType, append([]byte("app-to-client:"), message...))
		}
	}))
	remote.EnableHTTP2 = true
	remote.StartTLS()
	t.Cleanup(remote.Close)

	proxy := httptest.NewServer(newRemoteProxy(testRemoteAppTarget(t, remote), testRemoteAppTransport(t, remote)))
	t.Cleanup(proxy.Close)
	ordinary, err := http.Get(proxy.URL)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = io.Copy(io.Discard, ordinary.Body)
	_ = ordinary.Body.Close()
	select {
	case request := <-protocol:
		if request.ProtoMajor != 2 {
			t.Fatalf("ordinary Remote App protocol = HTTP/%d, want HTTP/2", request.ProtoMajor)
		}
	case <-time.After(time.Second):
		t.Fatal("ordinary Remote App request did not start")
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	connection, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(proxy.URL, "http"), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer connection.CloseNow()
	if err := connection.Write(ctx, websocket.MessageText, []byte("client-to-app")); err != nil {
		t.Fatal(err)
	}
	messageType, message, err := connection.Read(ctx)
	if err != nil || messageType != websocket.MessageText || string(message) != "app-to-client:client-to-app" {
		t.Fatalf("WebSocket response = (%v, %q, %v), want proxied bidirectional message", messageType, message, err)
	}
	select {
	case request := <-protocol:
		if request.ProtoMajor != 1 {
			t.Fatalf("WebSocket Remote App protocol = HTTP/%d, want HTTP/1", request.ProtoMajor)
		}
		if !headerHasToken(request.Header.Values("Connection"), "upgrade") || !strings.EqualFold(request.Header.Get("Upgrade"), "websocket") {
			t.Fatalf("WebSocket upgrade headers = %q / %q, want Connection: Upgrade and Upgrade: websocket", request.Header.Values("Connection"), request.Header.Get("Upgrade"))
		}
	case <-time.After(time.Second):
		t.Fatal("WebSocket Remote App did not receive request")
	}
}

func TestRemoteAppTransportUsesDefaultPolicy(t *testing.T) {
	defaultTransport := http.DefaultTransport.(*http.Transport)
	transport := newRemoteAppTransport(remoteTransportDependencies{})

	for name, pool := range map[string]*http.Transport{"ordinary": transport.ordinary, "upgrade": transport.upgrade} {
		if pool == defaultTransport {
			t.Fatalf("%s Remote App pool reused http.DefaultTransport", name)
		}
		if pool.Proxy != nil {
			t.Fatalf("%s Remote App pool retained environment proxy selection", name)
		}
		if pool.DialContext == nil || pool.DialTLSContext == nil {
			t.Fatalf("%s Remote App pool did not install both safe dial boundaries", name)
		}
		if pool.MaxIdleConns != defaultTransport.MaxIdleConns ||
			pool.MaxConnsPerHost != defaultTransport.MaxConnsPerHost ||
			(pool.TLSClientConfig == nil) != (defaultTransport.TLSClientConfig == nil) {
			t.Fatalf("%s Remote App pool did not retain default transport policy", name)
		}
		if pool.TLSHandshakeTimeout != 10*time.Second ||
			pool.ResponseHeaderTimeout != 30*time.Second ||
			pool.IdleConnTimeout != 90*time.Second ||
			pool.ExpectContinueTimeout != time.Second {
			t.Fatalf("%s Remote App timeouts = (%v, %v, %v, %v), want (10s, 30s, 90s, 1s)", name,
				pool.TLSHandshakeTimeout, pool.ResponseHeaderTimeout, pool.IdleConnTimeout, pool.ExpectContinueTimeout)
		}
	}
	if transport.ordinary.ForceAttemptHTTP2 != defaultTransport.ForceAttemptHTTP2 {
		t.Fatal("ordinary Remote App pool did not retain default HTTP/2 policy")
	}
	if transport.upgrade.Protocols == nil || !transport.upgrade.Protocols.HTTP1() || transport.upgrade.Protocols.HTTP2() {
		t.Fatal("upgrade Remote App pool is not explicitly HTTP/1-only")
	}
}

func TestRemoteAppTransportClosesIdleConnectionsInBothPools(t *testing.T) {
	var closed atomic.Int32
	remote := httptest.NewUnstartedServer(http.HandlerFunc(func(writer http.ResponseWriter, _ *http.Request) {
		_, _ = io.WriteString(writer, "ok")
	}))
	remote.EnableHTTP2 = true
	remote.Config.ConnState = func(_ net.Conn, state http.ConnState) {
		if state == http.StateClosed {
			closed.Add(1)
		}
	}
	remote.StartTLS()
	t.Cleanup(remote.Close)
	target := testRemoteAppTarget(t, remote)
	transport := testRemoteAppTransport(t, remote)

	for name, pool := range map[string]*http.Transport{"ordinary": transport.ordinary, "upgrade": transport.upgrade} {
		request, err := http.NewRequest(http.MethodGet, target.String(), nil)
		if err != nil {
			t.Fatal(err)
		}
		response, err := pool.RoundTrip(request)
		if err != nil {
			t.Fatalf("%s pool request: %v", name, err)
		}
		_, _ = io.Copy(io.Discard, response.Body)
		_ = response.Body.Close()
	}
	transport.CloseIdleConnections()
	deadline := time.After(time.Second)
	for closed.Load() < 2 {
		select {
		case <-deadline:
			t.Fatalf("closed Remote App idle connections = %d, want one per pool", closed.Load())
		case <-time.After(10 * time.Millisecond):
		}
	}
}

func TestRemoteAppTransportNormalizesDialerDefaults(t *testing.T) {
	dial := safeRemoteDialerWithDependencies(remoteTransportDependencies{
		resolve: func(context.Context, string, string) ([]netip.Addr, error) {
			return []netip.Addr{netip.MustParseAddr("192.0.2.1")}, nil
		},
		dial: func(ctx context.Context, network, address string) (net.Conn, error) {
			deadline, ok := ctx.Deadline()
			if !ok {
				t.Fatal("safe dialer did not install a setup deadline")
			}
			remaining := time.Until(deadline)
			if remaining < 29*time.Second || remaining > remoteSetupTimeout {
				t.Fatalf("setup deadline remaining = %v, want approximately 30s", remaining)
			}
			return nil, context.Canceled
		},
	})
	if connection, err := dial(context.Background(), "tcp", "app.example.com:443"); connection != nil || err == nil {
		t.Fatalf("normalized dial = (%v, %v), want failed default-bound dial", connection, err)
	}
}

func TestRemoteAppDialerSharesSetupDeadlineAcrossCandidates(t *testing.T) {
	dialCalls := 0
	dial := safeRemoteDialerWithDependencies(remoteTransportDependencies{
		resolve: func(context.Context, string, string) ([]netip.Addr, error) {
			return []netip.Addr{
				netip.MustParseAddr("192.0.2.1"),
				netip.MustParseAddr("192.0.2.2"),
			}, nil
		},
		dial: func(ctx context.Context, network, address string) (net.Conn, error) {
			dialCalls++
			<-ctx.Done()
			return nil, ctx.Err()
		},
		setupTimeout: 20 * time.Millisecond,
	})

	connection, err := dial(context.Background(), "tcp", "app.example.com:443")
	if connection != nil || !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("dial = (%v, %v), want setup deadline", connection, err)
	}
	if dialCalls != 1 {
		t.Fatalf("dial calls = %d, want one before the shared deadline", dialCalls)
	}
}

func TestRemoteAppDialerNeverDialsLoopbackResolution(t *testing.T) {
	dial := safeRemoteDialer(func(context.Context, string, string) ([]netip.Addr, error) {
		return []netip.Addr{netip.MustParseAddr("127.0.0.1")}, nil
	})
	if connection, err := dial(context.Background(), "tcp", "app.example.com:443"); err == nil || connection != nil {
		t.Fatalf("loopback resolution dial = (%v, %v), want rejection", connection, err)
	}
}

func TestRemoteAppDialerNeverDialsIPv4MappedLoopbackResolution(t *testing.T) {
	dial := safeRemoteDialer(func(context.Context, string, string) ([]netip.Addr, error) {
		return []netip.Addr{netip.MustParseAddr("::ffff:127.0.0.1")}, nil
	})
	if connection, err := dial(context.Background(), "tcp", "app.example.com:443"); err == nil || connection != nil {
		t.Fatalf("IPv4-mapped loopback resolution dial = (%v, %v), want rejection", connection, err)
	}
}

func TestRemoteAppDialerRejectsUnsafeCandidates(t *testing.T) {
	t.Run("literal loopback", func(t *testing.T) {
		called := false
		dial := safeRemoteDialerWithDependencies(remoteTransportDependencies{
			dial: func(context.Context, string, string) (net.Conn, error) {
				called = true
				return nil, nil
			},
		})
		if connection, err := dial(context.Background(), "tcp", "[::ffff:127.0.0.1]:443"); connection != nil || err == nil {
			t.Fatalf("literal loopback dial = (%v, %v), want rejection", connection, err)
		}
		if called {
			t.Fatal("literal IPv4-mapped loopback reached dialer")
		}
	})
	t.Run("literal unspecified", func(t *testing.T) {
		called := false
		dial := safeRemoteDialerWithDependencies(remoteTransportDependencies{
			dial: func(context.Context, string, string) (net.Conn, error) {
				called = true
				return nil, nil
			},
		})
		if connection, err := dial(context.Background(), "tcp", "[::]:443"); connection != nil || err == nil {
			t.Fatalf("literal unspecified dial = (%v, %v), want rejection", connection, err)
		}
		if called {
			t.Fatal("literal unspecified address reached dialer")
		}
	})
	t.Run("mixed resolution", func(t *testing.T) {
		var dialed []string
		dial := safeRemoteDialerWithDependencies(remoteTransportDependencies{
			resolve: func(context.Context, string, string) ([]netip.Addr, error) {
				return []netip.Addr{
					netip.MustParseAddr("127.0.0.1"),
					netip.MustParseAddr("::ffff:127.0.0.1"),
					netip.MustParseAddr("::"),
					netip.MustParseAddr("192.0.2.1"),
				}, nil
			},
			dial: func(_ context.Context, _ string, address string) (net.Conn, error) {
				dialed = append(dialed, address)
				return nil, errors.New("test dial failure")
			},
		})
		if connection, err := dial(context.Background(), "tcp", "app.example.com:443"); connection != nil || err == nil {
			t.Fatalf("mixed resolution dial = (%v, %v), want safe-candidate failure", connection, err)
		}
		if len(dialed) != 1 || dialed[0] != "192.0.2.1:443" {
			t.Fatalf("dialed candidates = %v, want only safe 192.0.2.1:443", dialed)
		}
	})
}

func TestLoopbackProxyReplacesForwardingHeadersAndAuthority(t *testing.T) {
	received := make(chan *http.Request, 1)
	localApp := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		received <- request.Clone(request.Context())
		writer.WriteHeader(http.StatusNoContent)
	}))
	defer localApp.Close()
	port, portText := localAppPort(t, localApp.URL)
	proxy, err := newLoopbackProxy(port)
	if err != nil {
		t.Fatal(err)
	}

	request := httptest.NewRequest(http.MethodGet, "https://portal.example.ts.net/app", nil)
	request.RemoteAddr = "100.64.0.7:54321"
	request.Header.Set("Forwarded", "for=attacker;host=attacker.example;proto=http")
	request.Header.Set("X-Forwarded-For", "192.0.2.1")
	request.Header.Set("X-Forwarded-Host", "attacker.example")
	request.Header.Set("X-Forwarded-Proto", "http")
	proxy.ServeHTTP(httptest.NewRecorder(), request)

	got := <-received
	if got.Host != "127.0.0.1:"+portText {
		t.Fatalf("Local App Host = %q, want loopback authority", got.Host)
	}
	if forwarded := got.Header.Get("Forwarded"); forwarded != "" {
		t.Fatalf("Forwarded = %q, want removed", forwarded)
	}
	if forwardedFor := got.Header.Values("X-Forwarded-For"); len(forwardedFor) != 1 || forwardedFor[0] != "100.64.0.7" {
		t.Fatalf("X-Forwarded-For = %q, want actual client address", forwardedFor)
	}
	if forwardedHost := got.Header.Values("X-Forwarded-Host"); len(forwardedHost) != 1 || forwardedHost[0] != "portal.example.ts.net" {
		t.Fatalf("X-Forwarded-Host = %q, want public host", forwardedHost)
	}
	if forwardedProto := got.Header.Values("X-Forwarded-Proto"); len(forwardedProto) != 1 || forwardedProto[0] != "https" {
		t.Fatalf("X-Forwarded-Proto = %q, want canonical HTTPS scheme", forwardedProto)
	}
}

func TestLoopbackProxyDoesNotLogTrafficSecrets(t *testing.T) {
	const (
		requestSecret  = "request-body-do-not-log"
		responseSecret = "response-body-do-not-log"
		cookieSecret   = "cookie-do-not-log"
		authSecret     = "authorization-do-not-log"
	)
	localApp := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		_, _ = io.Copy(io.Discard, request.Body)
		writer.Header().Set("Set-Cookie", "session="+cookieSecret)
		_, _ = io.WriteString(writer, responseSecret)
	}))
	defer localApp.Close()
	port, _ := localAppPort(t, localApp.URL)

	var logs bytes.Buffer
	previousWriter := log.Writer()
	previousFlags := log.Flags()
	previousPrefix := log.Prefix()
	log.SetOutput(&logs)
	log.SetFlags(0)
	log.SetPrefix("")
	t.Cleanup(func() {
		log.SetOutput(previousWriter)
		log.SetFlags(previousFlags)
		log.SetPrefix(previousPrefix)
	})

	proxy, err := newLoopbackProxy(port)
	if err != nil {
		t.Fatal(err)
	}
	request := httptest.NewRequest(http.MethodPost, "https://portal.example.ts.net/", strings.NewReader(requestSecret))
	request.Header.Set("Cookie", "session="+cookieSecret)
	request.Header.Set("Authorization", "Bearer "+authSecret)
	request.Header.Set("Proxy-Authorization", "Bearer "+authSecret)
	proxy.ServeHTTP(httptest.NewRecorder(), request)

	unavailable, err := newLoopbackProxy(1)
	if err != nil {
		t.Fatal(err)
	}
	failedRequest := httptest.NewRequest(http.MethodPost, "https://portal.example.ts.net/", strings.NewReader(requestSecret))
	failedRequest.Header.Set("Cookie", "session="+cookieSecret)
	failedRequest.Header.Set("Authorization", "Bearer "+authSecret)
	unavailable.ServeHTTP(httptest.NewRecorder(), failedRequest)

	for _, secret := range []string{requestSecret, responseSecret, cookieSecret, authSecret} {
		if strings.Contains(logs.String(), secret) {
			t.Fatalf("traffic secret appeared in logs")
		}
	}
}

func TestLoopbackProxyStreamsImmediately(t *testing.T) {
	testLoopbackProxyImmediateWrite(t, "application/octet-stream", "first chunk\n", true)
}

func TestLoopbackProxyFlushesSSEImmediately(t *testing.T) {
	testLoopbackProxyImmediateWrite(t, "text/event-stream", "data: first\n\n", false)
}

func testLoopbackProxyImmediateWrite(t *testing.T, contentType, firstWrite string, fixedLength bool) {
	t.Helper()
	release := make(chan struct{})
	localApp := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, _ *http.Request) {
		writer.Header().Set("Content-Type", contentType)
		if fixedLength {
			writer.Header().Set("Content-Length", strconv.Itoa(len(firstWrite)+len("finished\n")))
		}
		_, _ = io.WriteString(writer, firstWrite)
		writer.(http.Flusher).Flush()
		<-release
		_, _ = io.WriteString(writer, "finished\n")
	}))
	defer localApp.Close()
	proxy := newTestProxyServer(t, localApp.URL)
	defer proxy.Close()

	client := &http.Client{Timeout: 2 * time.Second}
	response, err := client.Get(proxy.URL)
	if err != nil {
		close(release)
		t.Fatal(err)
	}
	defer response.Body.Close()
	delivered := make([]byte, len(firstWrite))
	_, err = io.ReadFull(response.Body, delivered)
	if err != nil {
		close(release)
		t.Fatal(err)
	}
	if string(delivered) != firstWrite {
		close(release)
		t.Fatalf("first delivery = %q, want response before Local App completion", delivered)
	}
	close(release)
}

func TestLoopbackProxyProxiesWebSocketBidirectionally(t *testing.T) {
	localApp := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		connection, err := websocket.Accept(writer, request, nil)
		if err != nil {
			return
		}
		defer connection.CloseNow()
		messageType, message, err := connection.Read(request.Context())
		if err != nil {
			return
		}
		_ = connection.Write(request.Context(), messageType, append([]byte("app-to-client:"), message...))
	}))
	defer localApp.Close()
	proxy := newTestProxyServer(t, localApp.URL)
	defer proxy.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	connection, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(proxy.URL, "http"), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer connection.CloseNow()
	if err := connection.Write(ctx, websocket.MessageText, []byte("client-to-app")); err != nil {
		t.Fatal(err)
	}
	messageType, message, err := connection.Read(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if messageType != websocket.MessageText || string(message) != "app-to-client:client-to-app" {
		t.Fatalf("WebSocket response = (%v, %q), want distinct bidirectional messages", messageType, message)
	}
}

func TestLoopbackProxyPropagatesCancellation(t *testing.T) {
	requestEntered := make(chan struct{})
	requestCanceled := make(chan struct{})
	localApp := httptest.NewServer(http.HandlerFunc(func(_ http.ResponseWriter, request *http.Request) {
		close(requestEntered)
		<-request.Context().Done()
		close(requestCanceled)
	}))
	defer localApp.Close()
	proxy := newTestProxyServer(t, localApp.URL)
	defer proxy.Close()

	ctx, cancel := context.WithCancel(context.Background())
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, proxy.URL, nil)
	if err != nil {
		t.Fatal(err)
	}
	requestDone := make(chan error, 1)
	go func() {
		response, err := http.DefaultClient.Do(request)
		if response != nil {
			_ = response.Body.Close()
		}
		requestDone <- err
	}()
	select {
	case <-requestEntered:
	case <-time.After(2 * time.Second):
		t.Fatal("Local App request did not start")
	}
	cancel()
	select {
	case <-requestCanceled:
	case <-time.After(2 * time.Second):
		t.Fatal("client cancellation did not reach Local App")
	}
	select {
	case err := <-requestDone:
		if err == nil {
			t.Fatal("client request completed without cancellation error")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("client request did not finish after cancellation")
	}
}

func newTestProxyServer(t *testing.T, localAppURL string) *httptest.Server {
	t.Helper()
	port, _ := localAppPort(t, localAppURL)
	proxy, err := newLoopbackProxy(port)
	if err != nil {
		t.Fatal(err)
	}
	return httptest.NewServer(proxy)
}

func startRemoteAppServer(t *testing.T, useTLS bool, handler http.Handler) *httptest.Server {
	t.Helper()
	server := httptest.NewUnstartedServer(handler)
	if useTLS {
		server.StartTLS()
	} else {
		server.Start()
	}
	t.Cleanup(server.Close)
	return server
}

func newTestRemoteProxyServer(t *testing.T, remote *httptest.Server) *httptest.Server {
	t.Helper()
	remoteURL, err := url.Parse(remote.URL)
	if err != nil {
		t.Fatal(err)
	}
	_, port, err := net.SplitHostPort(remoteURL.Host)
	if err != nil {
		t.Fatal(err)
	}
	transport := http.DefaultTransport.(*http.Transport).Clone()
	if remoteURL.Scheme == "https" {
		transport = remote.Client().Transport.(*http.Transport).Clone()
	}
	transport.DialContext = func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, remoteURL.Host)
	}
	target := &url.URL{Scheme: remoteURL.Scheme, Host: "app.example.com:" + port}
	proxy := httptest.NewServer(newRemoteProxy(target, transport))
	t.Cleanup(proxy.Close)
	return proxy
}

func testRemoteAppTarget(t *testing.T, remote *httptest.Server) *url.URL {
	t.Helper()
	remoteURL, err := url.Parse(remote.URL)
	if err != nil {
		t.Fatal(err)
	}
	_, port, err := net.SplitHostPort(remoteURL.Host)
	if err != nil {
		t.Fatal(err)
	}
	return &url.URL{Scheme: "https", Host: "example.com:" + port}
}

func testRemoteAppTransport(t *testing.T, remote *httptest.Server) *remoteAppTransport {
	t.Helper()
	remoteURL, err := url.Parse(remote.URL)
	if err != nil {
		t.Fatal(err)
	}
	transport := newRemoteAppTransport(remoteTransportDependencies{
		resolve: func(context.Context, string, string) ([]netip.Addr, error) {
			return []netip.Addr{netip.MustParseAddr("192.0.2.1")}, nil
		},
		dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, network, remoteURL.Host)
		},
	})
	tlsConfig := remote.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
	transport.ordinary.TLSClientConfig = tlsConfig.Clone()
	transport.upgrade.TLSClientConfig = tlsConfig.Clone()
	return transport
}

func localAppPort(t *testing.T, localAppURL string) (int, string) {
	t.Helper()
	_, portText, err := net.SplitHostPort(strings.TrimPrefix(localAppURL, "http://"))
	if err != nil {
		t.Fatal(err)
	}
	port, err := strconv.Atoi(portText)
	if err != nil {
		t.Fatal(err)
	}
	return port, portText
}

func TestLoopbackProxyReturnsBadGatewayWhenLocalAppUnavailable(t *testing.T) {
	proxy, err := newLoopbackProxy(1)
	if err != nil {
		t.Fatal(err)
	}
	response := httptest.NewRecorder()
	proxy.ServeHTTP(response, httptest.NewRequest(http.MethodGet, "https://portal.example.ts.net/", nil))
	if response.Code != http.StatusBadGateway {
		t.Fatalf("status = %d, want %d", response.Code, http.StatusBadGateway)
	}
}

func TestLoopbackProxyAcceptsOnlyPortBoundaries(t *testing.T) {
	for _, port := range []int{1, 65535} {
		proxy, err := newLoopbackProxy(port)
		if err != nil || proxy == nil {
			t.Fatalf("newLoopbackProxy(%d) = (%v, %v), want proxy", port, proxy, err)
		}
	}
	for _, port := range []int{-1, 0, 65536} {
		if proxy, err := newLoopbackProxy(port); err == nil || proxy != nil {
			t.Fatalf("newLoopbackProxy(%d) = (%v, %v), want rejection", port, proxy, err)
		}
	}
}

func TestLoopbackDestinationCannotContainHostSchemePathOrURL(t *testing.T) {
	for _, port := range []int{80, 8787} {
		if got := loopbackDestination(port).String(); got != "http://127.0.0.1:"+strconv.Itoa(port) {
			t.Fatalf("destination = %q, want internally constructed loopback URL", got)
		}
	}
}

func TestRemoteProxyCloseCanRetryAfterUnconfirmedListenerClose(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	flaky := &flakyCloseListener{Listener: listener}
	flaky.failuresRemaining.Store(1)
	proxy := startProxyServer(
		context.Background(),
		flaky,
		newRemoteProxy(&url.URL{Scheme: "https", Host: "app.example.com:443"}, &http.Transport{}),
		nil,
	)

	if err := proxy.close(context.Background()); err == nil {
		t.Fatal("first close succeeded, want unconfirmed close failure")
	}
	done := make(chan error, 1)
	go func() { done <- proxy.close(context.Background()) }()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("retry close: %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("retry close blocked after Serve result was already collected")
	}
}

func TestProxyCloseHonorsDeadlineWhenListenerCloseDoesNotUnblockServe(t *testing.T) {
	listener := &unblockingFailureListener{entered: make(chan struct{}), release: make(chan struct{})}
	proxy := startProxyServer(context.Background(), listener, http.HandlerFunc(func(http.ResponseWriter, *http.Request) {}), nil)
	t.Cleanup(func() {
		close(listener.release)
		_ = proxy.close(context.Background())
	})
	waitForSignal(t, listener.entered, "proxy listener Accept")

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- proxy.close(ctx) }()
	select {
	case err := <-done:
		if !errors.Is(err, errInjectedListenerClose) {
			t.Fatalf("close = %v, want listener close error", err)
		}
	case <-time.After(time.Second):
		t.Fatal("close waited for Serve after its deadline")
	}
}

func TestProxyCloseDeadlineRetainsCloseGateUntilListenerCloseCompletes(t *testing.T) {
	listener := newBlockedCloseListener()
	proxy := startProxyServer(context.Background(), listener, http.HandlerFunc(func(http.ResponseWriter, *http.Request) {}), nil)
	defer listener.release()
	waitForSignal(t, listener.accepted, "proxy listener Accept")

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()
	if err := proxy.close(ctx); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("close = %v, want deadline", err)
	}
	waitForSignal(t, listener.closeEntered, "proxy listener close")
	select {
	case <-proxy.closeGate:
		proxy.closeGate <- struct{}{}
		t.Fatal("proxy close gate was released before listener.Close completed")
	case <-time.After(50 * time.Millisecond):
	}

	listener.release()
	select {
	case <-proxy.closeGate:
		proxy.closeGate <- struct{}{}
	case <-time.After(time.Second):
		t.Fatal("proxy close gate was not released after listener.Close completed")
	}
	if err := proxy.close(context.Background()); err != nil {
		t.Fatalf("retry close: %v", err)
	}
}

func TestProxyCloseClosesRemoteTransportIdleConnections(t *testing.T) {
	remote := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, _ *http.Request) {
		_, _ = io.WriteString(writer, "ok")
	}))
	defer remote.Close()
	remoteURL, err := url.Parse(remote.URL)
	if err != nil {
		t.Fatal(err)
	}
	_, port, err := net.SplitHostPort(remoteURL.Host)
	if err != nil {
		t.Fatal(err)
	}
	transport := &closeTrackingTransport{Transport: http.DefaultTransport.(*http.Transport).Clone()}
	transport.DialContext = func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, remoteURL.Host)
	}
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	proxy := startProxyServer(context.Background(), listener, newRemoteProxy(
		&url.URL{Scheme: "http", Host: "app.example.com:" + port}, transport,
	), nil)
	response, err := http.Get("http://" + listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	_, _ = io.Copy(io.Discard, response.Body)
	_ = response.Body.Close()

	if err := proxy.close(context.Background()); err != nil {
		t.Fatal(err)
	}
	if !transport.closed.Load() {
		t.Fatal("Remote App transport idle connections were not closed")
	}
}

func TestProxyServerHijackTracking(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	hijacked := make(chan struct{}, 2)
	exited := make(chan struct{}, 2)
	handler := http.HandlerFunc(func(writer http.ResponseWriter, _ *http.Request) {
		conn, rw, err := http.NewResponseController(writer).Hijack()
		if err != nil {
			return
		}
		defer func() {
			_ = conn.Close()
			exited <- struct{}{}
		}()
		_, _ = rw.WriteString("HTTP/1.1 101 Switching Protocols\r\n\r\n")
		_ = rw.Flush()
		hijacked <- struct{}{}
		buf := make([]byte, 64)
		for {
			n, err := rw.Read(buf)
			if n > 0 {
				_, _ = conn.Write(buf[:n])
			}
			if err != nil {
				return
			}
		}
	})
	proxy := startProxyServer(context.Background(), listener, handler, nil)

	dialHijacked := func() net.Conn {
		t.Helper()
		conn, err := net.Dial("tcp", listener.Addr().String())
		if err != nil {
			t.Fatal(err)
		}
		if _, err := io.WriteString(conn, "GET / HTTP/1.1\r\nHost: example\r\n\r\n"); err != nil {
			_ = conn.Close()
			t.Fatal(err)
		}
		waitForSignal(t, hijacked, "hijacked connection")
		buf := make([]byte, len("HTTP/1.1 101 Switching Protocols\r\n\r\n"))
		if _, err := io.ReadFull(conn, buf); err != nil {
			_ = conn.Close()
			t.Fatal(err)
		}
		return conn
	}

	// A finished hijacked connection must be untracked without leaking.
	first := dialHijacked()
	_ = first.Close()
	waitForSignal(t, exited, "first hijacked handler exit")
	deadline := time.Now().Add(time.Second)
	for {
		proxy.handler.mu.Lock()
		leaked := len(proxy.handler.hijacked)
		proxy.handler.mu.Unlock()
		if leaked == 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("tracked hijacked connections after close = %d, want 0", leaked)
		}
		time.Sleep(time.Millisecond)
	}

	// Replacing the handler must not drop a live hijacked connection.
	second := dialHijacked()
	defer second.Close()
	proxy.replaceHandler(http.NotFoundHandler())
	if _, err := io.WriteString(second, "ping"); err != nil {
		t.Fatal(err)
	}
	reply := make([]byte, 4)
	if _, err := io.ReadFull(second, reply); err != nil || string(reply) != "ping" {
		t.Fatalf("hijacked connection after replaceHandler = %q, %v; want ping", reply, err)
	}

	// Shutting down the proxy server must close the live hijacked connection.
	closeDone := make(chan error, 1)
	go func() { closeDone <- proxy.close(context.Background()) }()
	select {
	case err := <-closeDone:
		if err != nil {
			t.Fatalf("proxy.close: %v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("proxy.close blocked on live hijacked connection")
	}
	waitForSignal(t, exited, "second hijacked handler exit")
}

func TestProxyCloseHonorsDeadlineWhenHijackedCloseStalls(t *testing.T) {
	rawListener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	closeEntered := make(chan struct{})
	releaseClose := make(chan struct{})
	var releaseOnce sync.Once
	release := func() { releaseOnce.Do(func() { close(releaseClose) }) }
	t.Cleanup(release)

	listener := &stalledConnCloseListener{
		Listener:     rawListener,
		closeEntered: closeEntered,
		releaseClose: releaseClose,
	}
	hijacked := make(chan struct{}, 1)
	handler := http.HandlerFunc(func(writer http.ResponseWriter, _ *http.Request) {
		conn, rw, err := http.NewResponseController(writer).Hijack()
		if err != nil {
			return
		}
		_, _ = rw.WriteString("HTTP/1.1 101 Switching Protocols\r\n\r\n")
		_ = rw.Flush()
		hijacked <- struct{}{}
		_, _ = io.Copy(io.Discard, rw)
		_ = conn.Close()
	})
	proxy := startProxyServer(context.Background(), listener, handler, nil)
	t.Cleanup(func() {
		release()
		_ = proxy.close(context.Background())
	})

	client, err := net.Dial("tcp", rawListener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	if _, err := io.WriteString(client, "GET / HTTP/1.1\r\nHost: example\r\n\r\n"); err != nil {
		t.Fatal(err)
	}
	waitForSignal(t, hijacked, "hijacked connection")

	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	start := time.Now()
	err = proxy.close(ctx)
	elapsed := time.Since(start)
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("proxy.close = %v, want DeadlineExceeded", err)
	}
	if elapsed >= 500*time.Millisecond {
		t.Fatalf("proxy.close took %v, exceeded deadline", elapsed)
	}
	waitForSignal(t, closeEntered, "stalled hijacked conn Close")
}

type stalledConnCloseListener struct {
	net.Listener
	closeEntered chan struct{}
	releaseClose chan struct{}
	enterOnce    sync.Once
}

func (l *stalledConnCloseListener) Accept() (net.Conn, error) {
	conn, err := l.Listener.Accept()
	if err != nil {
		return nil, err
	}
	return &stalledCloseConn{
		Conn:         conn,
		closeEntered: l.closeEntered,
		releaseClose: l.releaseClose,
		enterOnce:    &l.enterOnce,
	}, nil
}

type stalledCloseConn struct {
	net.Conn
	closeEntered chan struct{}
	releaseClose chan struct{}
	enterOnce    *sync.Once
}

func (c *stalledCloseConn) Close() error {
	c.enterOnce.Do(func() { close(c.closeEntered) })
	<-c.releaseClose
	return c.Conn.Close()
}

type flakyCloseListener struct {
	net.Listener
	failuresRemaining atomic.Int32
}

type unblockingFailureListener struct {
	entered chan struct{}
	release chan struct{}
}

var errInjectedListenerClose = errors.New("injected listener close failure")

func (l *unblockingFailureListener) Accept() (net.Conn, error) {
	close(l.entered)
	<-l.release
	return nil, net.ErrClosed
}

func (*unblockingFailureListener) Close() error   { return errInjectedListenerClose }
func (*unblockingFailureListener) Addr() net.Addr { return &net.TCPAddr{} }

type blockedCloseListener struct {
	accepted     chan struct{}
	closeEntered chan struct{}
	releaseClose chan struct{}
	closed       chan struct{}
	acceptOnce   sync.Once
	closeOnce    sync.Once
	closedOnce   sync.Once
	releaseOnce  sync.Once
}

func newBlockedCloseListener() *blockedCloseListener {
	return &blockedCloseListener{
		accepted:     make(chan struct{}),
		closeEntered: make(chan struct{}),
		releaseClose: make(chan struct{}),
		closed:       make(chan struct{}),
	}
}

func (l *blockedCloseListener) Accept() (net.Conn, error) {
	l.acceptOnce.Do(func() { close(l.accepted) })
	<-l.closed
	return nil, net.ErrClosed
}

func (l *blockedCloseListener) Close() error {
	l.closeOnce.Do(func() { close(l.closeEntered) })
	<-l.releaseClose
	l.closedOnce.Do(func() { close(l.closed) })
	return nil
}

func (*blockedCloseListener) Addr() net.Addr { return &net.TCPAddr{} }

func (l *blockedCloseListener) release() { l.releaseOnce.Do(func() { close(l.releaseClose) }) }

type responseFailureRoundTripper struct {
	err error
}

func (r responseFailureRoundTripper) RoundTrip(*http.Request) (*http.Response, error) {
	return &http.Response{
		StatusCode: http.StatusOK,
		Body:       io.NopCloser(strings.NewReader("response-body-do-not-log")),
	}, r.err
}

type closeTrackingTransport struct {
	*http.Transport
	closed atomic.Bool
}

func (t *closeTrackingTransport) CloseIdleConnections() {
	t.closed.Store(true)
	t.Transport.CloseIdleConnections()
}

func (l *flakyCloseListener) Close() error {
	if l.failuresRemaining.Add(-1) >= 0 {
		return errors.New("injected listener close failure")
	}
	return l.Listener.Close()
}

func safeRemoteDialer(resolve func(context.Context, string, string) ([]netip.Addr, error)) func(context.Context, string, string) (net.Conn, error) {
	return safeRemoteDialerWithDependencies(remoteTransportDependencies{resolve: resolve})
}

func TestDialLoopbackOrderAndConstraints(t *testing.T) {
	t.Run("prefers IPv4 without dialing IPv6", func(t *testing.T) {
		var attempts []string
		client, server := net.Pipe()
		defer client.Close()
		defer server.Close()
		conn, err := dialLoopbackWith(context.Background(), func(_ context.Context, network, address string) (net.Conn, error) {
			attempts = append(attempts, network+" "+address)
			return client, nil
		}, 8787)
		if err != nil {
			t.Fatalf("dialLoopbackWith: %v", err)
		}
		if conn != client {
			t.Fatal("returned unexpected connection")
		}
		if len(attempts) != 1 || attempts[0] != "tcp4 127.0.0.1:8787" {
			t.Fatalf("attempts = %v, want only tcp4 127.0.0.1:8787", attempts)
		}
	})

	t.Run("falls back to IPv6 loopback and tries nothing else", func(t *testing.T) {
		var attempts []string
		client, server := net.Pipe()
		defer client.Close()
		defer server.Close()
		conn, err := dialLoopbackWith(context.Background(), func(_ context.Context, network, address string) (net.Conn, error) {
			attempts = append(attempts, network+" "+address)
			if network == "tcp4" {
				return nil, errors.New("v4 refused")
			}
			return client, nil
		}, 8787)
		if err != nil {
			t.Fatalf("dialLoopbackWith: %v", err)
		}
		if conn != client {
			t.Fatal("returned unexpected connection")
		}
		want := []string{"tcp4 127.0.0.1:8787", "tcp6 [::1]:8787"}
		if len(attempts) != len(want) || attempts[0] != want[0] || attempts[1] != want[1] {
			t.Fatalf("attempts = %v, want %v", attempts, want)
		}
	})

	t.Run("rejects port zero without dialing", func(t *testing.T) {
		dialed := false
		if conn, err := dialLoopbackWith(context.Background(), func(context.Context, string, string) (net.Conn, error) {
			dialed = true
			return nil, errors.New("unexpected dial")
		}, 0); err == nil || conn != nil {
			t.Fatalf("dialLoopbackWith(0) = (%v, %v), want error", conn, err)
		}
		if dialed {
			t.Fatal("dialed port 0")
		}
	})

	t.Run("stops before IPv6 when context is canceled", func(t *testing.T) {
		ctx, cancel := context.WithCancel(context.Background())
		var attempts []string
		conn, err := dialLoopbackWith(ctx, func(_ context.Context, network, address string) (net.Conn, error) {
			attempts = append(attempts, network+" "+address)
			cancel()
			return nil, context.Canceled
		}, 8787)
		if !errors.Is(err, context.Canceled) || conn != nil {
			t.Fatalf("dialLoopbackWith = (%v, %v), want context.Canceled", conn, err)
		}
		if len(attempts) != 1 || attempts[0] != "tcp4 127.0.0.1:8787" {
			t.Fatalf("attempts = %v, want only IPv4 before cancellation", attempts)
		}
	})

	t.Run("loopback transport rejects non-loopback address", func(t *testing.T) {
		conn, err := defaultLoopbackTransport.DialContext(context.Background(), "tcp", "192.0.2.1:80")
		if err == nil || conn != nil {
			if conn != nil {
				_ = conn.Close()
			}
			t.Fatalf("DialContext(non-loopback) = (%v, %v), want error", conn, err)
		}
	})
}

func startIPv6OnlyServer(t *testing.T, handler http.Handler) (*httptest.Server, int, string) {
	t.Helper()
	listener, err := net.Listen("tcp6", "[::1]:0")
	if err != nil {
		t.Fatalf("listen tcp6 [::1]:0: %v", err)
	}
	server := httptest.NewUnstartedServer(handler)
	server.Listener = listener
	server.Start()
	t.Cleanup(server.Close)
	port := listener.Addr().(*net.TCPAddr).Port
	return server, port, strconv.Itoa(port)
}

func TestLoopbackProxyReachesIPv6OnlyServer(t *testing.T) {
	_, port, portText := startIPv6OnlyServer(t, http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		writer.Header().Set("X-Local-App-Host", request.Host)
		_, _ = io.WriteString(writer, request.URL.RequestURI())
	}))

	proxy, err := newLoopbackProxy(port)
	if err != nil {
		t.Fatalf("newLoopbackProxy: %v", err)
	}
	request := httptest.NewRequest(http.MethodGet, "https://portal.example.ts.net/ipv6/path?ok=1", nil)
	response := httptest.NewRecorder()
	proxy.ServeHTTP(response, request)

	if response.Code != http.StatusOK || response.Body.String() != "/ipv6/path?ok=1" {
		t.Fatalf("response = (%d, %q), want proxied IPv6 response", response.Code, response.Body.String())
	}
	wantHost := "127.0.0.1:" + portText
	if got := response.Header().Get("X-Local-App-Host"); got != wantHost {
		t.Fatalf("Local App Host = %q, want %q", got, wantHost)
	}
}

func TestLoopbackProxyUpgradesWebSocketToIPv6OnlyServer(t *testing.T) {
	_, port, _ := startIPv6OnlyServer(t, http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		connection, err := websocket.Accept(writer, request, nil)
		if err != nil {
			return
		}
		defer connection.CloseNow()
		messageType, message, err := connection.Read(request.Context())
		if err != nil {
			return
		}
		_ = connection.Write(request.Context(), messageType, append([]byte("ipv6-app:"), message...))
	}))

	proxyHandler, err := newLoopbackProxy(port)
	if err != nil {
		t.Fatalf("newLoopbackProxy: %v", err)
	}
	proxy := httptest.NewServer(proxyHandler)
	defer proxy.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	connection, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(proxy.URL, "http"), nil)
	if err != nil {
		t.Fatalf("websocket.Dial: %v", err)
	}
	defer connection.CloseNow()
	if err := connection.Write(ctx, websocket.MessageText, []byte("hello")); err != nil {
		t.Fatal(err)
	}
	messageType, message, err := connection.Read(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if messageType != websocket.MessageText || string(message) != "ipv6-app:hello" {
		t.Fatalf("WebSocket response = (%v, %q), want ipv6-app:hello", messageType, message)
	}
}

func TestLoopbackProxyPrefersIPv4WhenBothListen(t *testing.T) {
	var v4Listener, v6Listener net.Listener
	var port int
	for range 10 {
		l4, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		candidatePort := l4.Addr().(*net.TCPAddr).Port
		l6, err := net.Listen("tcp6", net.JoinHostPort("::1", strconv.Itoa(candidatePort)))
		if err != nil {
			_ = l4.Close()
			continue
		}
		v4Listener, v6Listener, port = l4, l6, candidatePort
		break
	}
	if v4Listener == nil || v6Listener == nil {
		t.Fatal("could not bind the same port on both 127.0.0.1 and ::1")
	}

	v4Server := httptest.NewUnstartedServer(http.HandlerFunc(func(writer http.ResponseWriter, _ *http.Request) {
		_, _ = io.WriteString(writer, "ipv4")
	}))
	v4Server.Listener = v4Listener
	v4Server.Start()
	defer v4Server.Close()

	v6Server := httptest.NewUnstartedServer(http.HandlerFunc(func(writer http.ResponseWriter, _ *http.Request) {
		_, _ = io.WriteString(writer, "ipv6")
	}))
	v6Server.Listener = v6Listener
	v6Server.Start()
	defer v6Server.Close()

	proxy, err := newLoopbackProxy(port)
	if err != nil {
		t.Fatalf("newLoopbackProxy: %v", err)
	}
	response := httptest.NewRecorder()
	proxy.ServeHTTP(response, httptest.NewRequest(http.MethodGet, "https://portal.example.ts.net/", nil))
	if response.Code != http.StatusOK || response.Body.String() != "ipv4" {
		t.Fatalf("response = (%d, %q), want IPv4 preference", response.Code, response.Body.String())
	}
}
