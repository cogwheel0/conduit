package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/net/tsaddr"
	"tailscale.com/tsnet"
)

type startConfig struct {
	Hostname     string            `json:"hostname"`
	ControlURL   string            `json:"controlUrl"`
	AuthKey      string            `json:"authKey"`
	CacheDir     string            `json:"cacheDir"`
	InitialState map[string]string `json:"initialState"`
}

type peerSnapshot struct {
	ID           string   `json:"id"`
	HostName     string   `json:"hostName"`
	DNSName      string   `json:"dnsName"`
	TailscaleIPs []string `json:"tailscaleIps"`
	OS           string   `json:"os"`
	Online       bool     `json:"online"`
	Active       bool     `json:"active"`
	Tags         []string `json:"tags"`
}

type statusEvent struct {
	Type           string   `json:"type"`
	State          string   `json:"state"`
	BackendState   string   `json:"backendState"`
	SelfIP         string   `json:"selfIp,omitempty"`
	SelfIPs        []string `json:"selfIps"`
	SelfDNSName    string   `json:"selfDnsName,omitempty"`
	SelfHostName   string   `json:"selfHostName,omitempty"`
	TailnetName    string   `json:"tailnetName,omitempty"`
	MagicDNSSuffix string   `json:"magicDnsSuffix,omitempty"`
	AuthURL        string   `json:"authUrl,omitempty"`
	ProxyPort      int      `json:"proxyPort"`
	ProxyUsername  string   `json:"proxyUsername,omitempty"`
	ProxyPassword  string   `json:"proxyPassword,omitempty"`
	// ProxyTailnetUsername, with the same password, is for requests that must
	// stay on the tailnet.
	ProxyTailnetUsername string `json:"proxyTailnetUsername,omitempty"`
	// SubnetRoutes are the addresses beyond the peers' own the tailnet
	// reaches: a change to them can give a server its route.
	SubnetRoutes []string       `json:"subnetRoutes"`
	Peers        []peerSnapshot `json:"peers"`
	ErrorMessage string         `json:"errorMessage,omitempty"`
}

type conduitNode struct {
	server *tsnet.Server
	store  *memoryStateStore
	proxy  *localTailscaleProxy
	local  *local.Client
	emit   func(jsonPayload string)
	// tailnet is nil only in tests that start no server.
	tailnet *tailnetDialer

	ctx       context.Context
	cancel    context.CancelFunc
	watchDone chan struct{}
	closeOnce sync.Once

	// emitMu serializes status events, and each one carries lastStatus as it
	// stands when its turn comes, so events never go back in time.
	emitMu sync.Mutex

	mu         sync.RWMutex
	lastStatus statusEvent
	// statusSeq numbers status reads in the order they start; appliedSeq is
	// the read lastStatus holds. A read that finishes after a later one has
	// landed is stale and dropped.
	statusSeq   uint64
	appliedSeq  uint64
	tempDir     string
	closed      bool
	lastAuthURL string
	lastErrMsg  string
	// rebinding says that rebind is at it; rebinds lets close wait for it.
	rebinding bool
	rebinds   sync.WaitGroup
}

func startConduitNode(cfg startConfig, emit func(jsonPayload string)) (*conduitNode, error) {
	hostname := strings.TrimSpace(cfg.Hostname)
	if hostname == "" {
		hostname = "conduit"
	}

	dir := strings.TrimSpace(cfg.CacheDir)
	tempDir := ""
	if dir == "" {
		var err error
		tempDir, err = os.MkdirTemp("", "conduit-tsnet-*")
		if err != nil {
			return nil, fmt.Errorf("create tsnet temp dir: %w", err)
		}
		dir = tempDir
	} else {
		dir = filepath.Join(dir, "tsnet")
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return nil, fmt.Errorf("create tsnet cache dir: %w", err)
		}
	}

	memStore := newMemoryStateStore(cfg.InitialState, func(key, valueBase64 string) {
		if emit != nil {
			emit(marshalStateWriteEvent(key, valueBase64))
		}
	})

	srv := &tsnet.Server{
		Dir:        dir,
		Store:      memStore,
		Hostname:   hostname,
		ControlURL: strings.TrimSpace(cfg.ControlURL),
		AuthKey:    strings.TrimSpace(cfg.AuthKey),
		// Never write logs to stdout/stderr (conduitd may use stdio for RPC).
		Logf:     func(string, ...any) {},
		UserLogf: func(string, ...any) {},
	}

	// Set once the server has started; nothing is told the proxy's port
	// before.
	var tailnet *tailnetDialer
	var node *conduitNode
	unanswered := &unansweredDials{
		limit: unansweredLimit,
		pause: unansweredPause,
		tell:  func() bool { return node.rebind("timeout") },
	}
	// A name can be looked up over the tailnet: no answer in time is none that
	// it is elsewhere.
	elsewhere := func(addr string) bool {
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		defer cancel()
		_, err := tailnet.routes(ctx, addr)
		return errors.Is(err, errNoTailnetRoute)
	}
	proxy, err := newLocalTailscaleProxy(unanswered.watch(saysNotAllowed(srv.Dial), elsewhere), unanswered.watch(saysNotAllowed(func(ctx context.Context, network, addr string) (net.Conn, error) {
		if tailnet == nil {
			return nil, errNodeNotRunning
		}
		return tailnet.dial(ctx, network, addr)
	}), nil))
	if err != nil {
		if tempDir != "" {
			_ = os.RemoveAll(tempDir)
		}
		return nil, fmt.Errorf("start local proxy: %w", err)
	}

	if err := srv.Start(); err != nil {
		_ = proxy.Close()
		_ = srv.Close()
		if tempDir != "" {
			_ = os.RemoveAll(tempDir)
		}
		return nil, fmt.Errorf("start tsnet: %w", err)
	}

	lc, err := srv.LocalClient()
	if err != nil {
		_ = proxy.Close()
		_ = srv.Close()
		if tempDir != "" {
			_ = os.RemoveAll(tempDir)
		}
		return nil, fmt.Errorf("tsnet local client: %w", err)
	}

	// The library accepts subnet routes by default on phones only. A server
	// set to Always behind a subnet router would have no route on the Mac.
	prefsCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	_, err = lc.EditPrefs(prefsCtx, &ipn.MaskedPrefs{
		Prefs:       ipn.Prefs{RouteAll: true},
		RouteAllSet: true,
	})
	cancel()
	if err != nil {
		_ = proxy.Close()
		_ = srv.Close()
		if tempDir != "" {
			_ = os.RemoveAll(tempDir)
		}
		return nil, fmt.Errorf("accept subnet routes: %w", err)
	}

	tailnet = newTailnetDialer(srv)
	node = runConduitNode(srv, memStore, proxy, tailnet, lc, emit, tempDir)
	return node, nil
}

// runConduitNode emits the starting status and starts watching the IPN bus.
func runConduitNode(
	srv *tsnet.Server,
	store *memoryStateStore,
	proxy *localTailscaleProxy,
	tailnet *tailnetDialer,
	lc *local.Client,
	emit func(jsonPayload string),
	tempDir string,
) *conduitNode {
	ctx, cancel := context.WithCancel(context.Background())
	node := &conduitNode{
		server:    srv,
		store:     store,
		proxy:     proxy,
		tailnet:   tailnet,
		local:     lc,
		emit:      emit,
		ctx:       ctx,
		cancel:    cancel,
		watchDone: make(chan struct{}),
		tempDir:   tempDir,
		lastStatus: statusEvent{
			Type:          "status",
			State:         "starting",
			BackendState:  "Starting",
			SelfIPs:       []string{},
			ProxyPort:     proxy.port,
			ProxyUsername: proxy.username,
			ProxyPassword: proxy.password,
			SubnetRoutes:  []string{},
			Peers:         []peerSnapshot{},

			ProxyTailnetUsername: proxy.tailnetUsername,
		},
	}

	node.emitLatestStatus()
	go func() {
		defer close(node.watchDone)
		node.watchLoop()
	}()
	return node
}

func (n *conduitNode) watchLoop() {
	n.refreshAndEmit()

	for {
		if n.ctx.Err() != nil {
			return
		}
		watcher, err := n.local.WatchIPNBus(
			n.ctx,
			ipn.NotifyInitialState|ipn.NotifyInitialStatus|ipn.NotifyPeerChanges,
		)
		if err != nil {
			if n.ctx.Err() != nil {
				return
			}
			n.recordError(err.Error())
			select {
			case <-n.ctx.Done():
				return
			case <-time.After(2 * time.Second):
				continue
			}
		}

		for {
			notify, err := watcher.Next()
			if err != nil {
				_ = watcher.Close()
				if n.ctx.Err() != nil {
					return
				}
				break
			}

			n.mu.Lock()
			if notify.BrowseToURL != nil {
				n.lastAuthURL = strings.TrimSpace(*notify.BrowseToURL)
			}
			if notify.ErrMessage != nil && strings.TrimSpace(*notify.ErrMessage) != "" {
				n.lastErrMsg = strings.TrimSpace(*notify.ErrMessage)
			}
			if notify.State != nil && *notify.State == ipn.Running {
				n.lastAuthURL = ""
				n.lastErrMsg = ""
			}
			n.mu.Unlock()

			if notify.State != nil ||
				notify.BrowseToURL != nil ||
				notify.SelfChange != nil ||
				notify.InitialStatus != nil ||
				notify.LoginFinished != nil ||
				len(notify.PeersChanged) > 0 ||
				len(notify.PeersRemoved) > 0 ||
				notify.ErrMessage != nil {
				n.refreshAndEmit()
			}
		}
	}
}

// refreshStatus reads the node's status and returns the latest known one,
// reporting whether this read is what lastStatus now holds.
func (n *conduitNode) refreshStatus() (statusEvent, bool) {
	n.mu.Lock()
	n.statusSeq++
	seq := n.statusSeq
	n.mu.Unlock()

	ctx, cancel := context.WithTimeout(n.ctx, 5*time.Second)
	defer cancel()
	st, err := n.local.Status(ctx)

	n.mu.Lock()
	defer n.mu.Unlock()
	// A closed node stays stopped.
	if n.closed || seq < n.appliedSeq {
		return n.lastStatus, false
	}
	n.appliedSeq = seq
	if err != nil {
		n.lastStatus.ErrorMessage = err.Error()
	} else {
		n.lastStatus = n.buildStatusEventLocked(st)
		if n.tailnet != nil {
			n.tailnet.running.Store(st.BackendState == ipn.Running.String())
		}
	}
	return n.lastStatus, true
}

func (n *conduitNode) refreshAndEmit() {
	if _, applied := n.refreshStatus(); applied {
		n.emitLatestStatus()
	}
}

func (n *conduitNode) recordError(msg string) {
	n.mu.Lock()
	if n.closed {
		n.mu.Unlock()
		return
	}
	n.lastErrMsg = msg
	n.lastStatus.State = "error"
	n.lastStatus.ErrorMessage = msg
	n.mu.Unlock()
	n.emitLatestStatus()
}

func (n *conduitNode) buildStatusEventLocked(st *ipnstate.Status) statusEvent {
	backendState := st.BackendState
	authURL := strings.TrimSpace(st.AuthURL)
	if authURL == "" {
		authURL = n.lastAuthURL
	}

	state := mapBackendState(backendState, authURL)
	errMsg := ""
	if state != "connected" {
		errMsg = n.lastErrMsg
	}

	selfIPs := make([]string, 0, len(st.TailscaleIPs))
	for _, ip := range st.TailscaleIPs {
		selfIPs = append(selfIPs, ip.String())
	}
	selfIP := ""
	for _, ip := range st.TailscaleIPs {
		if ip.Is4() {
			selfIP = ip.String()
			break
		}
	}
	if selfIP == "" && len(selfIPs) > 0 {
		selfIP = selfIPs[0]
	}

	selfDNS := ""
	selfHost := ""
	if st.Self != nil {
		selfDNS = strings.TrimSuffix(st.Self.DNSName, ".")
		selfHost = st.Self.HostName
	}

	tailnetName := ""
	magicSuffix := ""
	if st.CurrentTailnet != nil {
		tailnetName = st.CurrentTailnet.Name
		magicSuffix = strings.TrimSuffix(st.CurrentTailnet.MagicDNSSuffix, ".")
	}
	if magicSuffix == "" {
		magicSuffix = strings.TrimSuffix(st.MagicDNSSuffix, ".")
	}

	subnetRoutes := []string{}
	peers := make([]peerSnapshot, 0, len(st.Peer))
	for _, peer := range st.Peer {
		if peer == nil {
			continue
		}
		if peer.AllowedIPs != nil {
			for _, route := range peer.AllowedIPs.All() {
				if !route.IsSingleIP() || !tsaddr.IsTailscaleIP(route.Addr()) {
					subnetRoutes = append(subnetRoutes, route.String())
				}
			}
		}
		ips := make([]string, 0, len(peer.TailscaleIPs))
		for _, ip := range peer.TailscaleIPs {
			ips = append(ips, ip.String())
		}
		var tags []string
		if peer.Tags != nil {
			tags = make([]string, 0, peer.Tags.Len())
			for i := 0; i < peer.Tags.Len(); i++ {
				tags = append(tags, peer.Tags.At(i))
			}
		} else {
			tags = []string{}
		}
		peers = append(peers, peerSnapshot{
			ID:           string(peer.ID),
			HostName:     peer.HostName,
			DNSName:      strings.TrimSuffix(peer.DNSName, "."),
			TailscaleIPs: ips,
			OS:           peer.OS,
			Online:       peer.Online,
			Active:       peer.Active,
			Tags:         tags,
		})
	}
	slices.Sort(subnetRoutes)
	sort.Slice(peers, func(i, j int) bool {
		if peers[i].Online != peers[j].Online {
			return peers[i].Online
		}
		li := strings.ToLower(peers[i].HostName)
		lj := strings.ToLower(peers[j].HostName)
		if li != lj {
			return li < lj
		}
		return peers[i].ID < peers[j].ID
	})

	return statusEvent{
		Type:           "status",
		State:          state,
		BackendState:   backendState,
		SelfIP:         selfIP,
		SelfIPs:        selfIPs,
		SelfDNSName:    selfDNS,
		SelfHostName:   selfHost,
		TailnetName:    tailnetName,
		MagicDNSSuffix: magicSuffix,
		AuthURL:        authURL,
		ProxyPort:      n.proxy.port,
		ProxyUsername:  n.proxy.username,
		ProxyPassword:  n.proxy.password,
		SubnetRoutes:   slices.Compact(subnetRoutes),
		Peers:          peers,

		ProxyTailnetUsername: n.proxy.tailnetUsername,
		ErrorMessage:         errMsg,
	}
}

func mapBackendState(backendState string, authURL string) string {
	switch backendState {
	case "Running":
		return "connected"
	case "NeedsLogin":
		return "needs_login"
	case "NeedsMachineAuth":
		return "needs_login"
	case "Starting":
		if authURL != "" {
			return "needs_login"
		}
		return "connecting"
	case "Stopped":
		return "stopped"
	case "NoState":
		return "starting"
	default:
		if authURL != "" {
			return "needs_login"
		}
		return "connecting"
	}
}

func (n *conduitNode) emitLatestStatus() {
	if n.emit == nil {
		return
	}
	n.emitMu.Lock()
	defer n.emitMu.Unlock()
	n.mu.RLock()
	ev := n.lastStatus
	n.mu.RUnlock()
	raw, err := json.Marshal(ev)
	if err != nil {
		return
	}
	n.emit(string(raw))
}

// checkRoute emits whether the tailnet reaches addr (host:port), as the
// answer to question id: "tailnet", "none", or "unknown" when it cannot be
// told now.
func (n *conduitNode) checkRoute(id int64, addr string) {
	route := "unknown"
	if n.tailnet != nil {
		ctx, cancel := context.WithTimeout(n.ctx, 5*time.Second)
		defer cancel()
		switch _, err := n.tailnet.routes(ctx, addr); {
		case err == nil:
			route = "tailnet"
		case errors.Is(err, errNoTailnetRoute):
			route = "none"
		}
	}
	raw, err := json.Marshal(map[string]any{"type": "route", "id": id, "route": route})
	if err == nil && n.emit != nil {
		n.emit(string(raw))
	}
}

func (n *conduitNode) statusJSON() string {
	ev, _ := n.refreshStatus()
	raw, err := json.Marshal(ev)
	if err != nil {
		return `{"type":"status","state":"error","errorMessage":"failed to encode status"}`
	}
	return string(raw)
}

func (n *conduitNode) logout() error {
	n.mu.RLock()
	closed := n.closed
	n.mu.RUnlock()
	if closed {
		return errors.New("node is stopped")
	}

	ctx, cancel := context.WithTimeout(n.ctx, 10*time.Second)
	defer cancel()
	err := n.local.Logout(ctx)
	n.store.Clear()
	if n.emit != nil {
		n.emit(`{"type":"state_clear"}`)
	}
	n.close()
	if err != nil {
		return fmt.Errorf(
			"tailnet logout failed, so this device may still be listed in the tailnet; its local Tailscale state was cleared anyway: %w",
			err,
		)
	}
	return nil
}

// close stops the node. Once it returns, none of the node's goroutines are
// left to call the host.
func (n *conduitNode) close() {
	n.closeOnce.Do(func() {
		n.mu.Lock()
		n.closed = true
		n.lastStatus.State = "stopped"
		n.lastStatus.BackendState = "Stopped"
		n.lastStatus.ProxyPort = 0
		n.lastStatus.ProxyUsername = ""
		n.lastStatus.ProxyPassword = ""
		n.lastStatus.ProxyTailnetUsername = ""
		n.lastStatus.AuthURL = ""
		n.mu.Unlock()

		// Cancelling ends the watcher's bus read, status call, or retry wait.
		n.cancel()
		<-n.watchDone
		n.rebinds.Wait()
		_ = n.proxy.Close()
		_ = n.server.Close()
		if n.tempDir != "" {
			_ = os.RemoveAll(n.tempDir)
		}
		n.emitLatestStatus()
	})
}
