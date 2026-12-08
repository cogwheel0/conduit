package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnstate"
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
	Type           string         `json:"type"`
	State          string         `json:"state"`
	BackendState   string         `json:"backendState"`
	SelfIP         string         `json:"selfIp,omitempty"`
	SelfIPs        []string       `json:"selfIps"`
	SelfDNSName    string         `json:"selfDnsName,omitempty"`
	SelfHostName   string         `json:"selfHostName,omitempty"`
	TailnetName    string         `json:"tailnetName,omitempty"`
	MagicDNSSuffix string         `json:"magicDnsSuffix,omitempty"`
	AuthURL        string         `json:"authUrl,omitempty"`
	ProxyPort      int            `json:"proxyPort"`
	ProxyUsername  string         `json:"proxyUsername,omitempty"`
	ProxyPassword  string         `json:"proxyPassword,omitempty"`
	Peers          []peerSnapshot `json:"peers"`
	ErrorMessage   string         `json:"errorMessage,omitempty"`
}

type conduitNode struct {
	server *tsnet.Server
	store  *memoryStateStore
	proxy  *localTailscaleProxy
	local  *local.Client
	emit   func(jsonPayload string)

	ctx    context.Context
	cancel context.CancelFunc

	mu          sync.RWMutex
	lastStatus  statusEvent
	tempDir     string
	closed      bool
	lastAuthURL string
	lastErrMsg  string
}

func startConduitNode(cfg startConfig, emit func(jsonPayload string)) (*conduitNode, error) {
	ctx, cancel := context.WithCancel(context.Background())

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
			cancel()
			return nil, fmt.Errorf("create tsnet temp dir: %w", err)
		}
		dir = tempDir
	} else {
		dir = filepath.Join(dir, "tsnet")
		if err := os.MkdirAll(dir, 0o700); err != nil {
			cancel()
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

	proxy, err := newLocalTailscaleProxy(srv.Dial)
	if err != nil {
		cancel()
		if tempDir != "" {
			_ = os.RemoveAll(tempDir)
		}
		return nil, fmt.Errorf("start local proxy: %w", err)
	}

	node := &conduitNode{
		server:  srv,
		store:   memStore,
		proxy:   proxy,
		emit:    emit,
		ctx:     ctx,
		cancel:  cancel,
		tempDir: tempDir,
		lastStatus: statusEvent{
			Type:          "status",
			State:         "starting",
			BackendState:  "Starting",
			SelfIPs:       []string{},
			ProxyPort:     proxy.port,
			ProxyUsername: proxy.username,
			ProxyPassword: proxy.password,
			Peers:         []peerSnapshot{},
		},
	}

	if err := srv.Start(); err != nil {
		_ = proxy.Close()
		_ = srv.Close()
		cancel()
		if tempDir != "" {
			_ = os.RemoveAll(tempDir)
		}
		return nil, fmt.Errorf("start tsnet: %w", err)
	}

	lc, err := srv.LocalClient()
	if err != nil {
		_ = proxy.Close()
		_ = srv.Close()
		cancel()
		if tempDir != "" {
			_ = os.RemoveAll(tempDir)
		}
		return nil, fmt.Errorf("tsnet local client: %w", err)
	}
	node.local = lc

	node.emitStatusSnapshot(node.lastStatus)
	go node.watchLoop()

	return node, nil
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

func (n *conduitNode) refreshStatus() statusEvent {
	ctx, cancel := context.WithTimeout(n.ctx, 5*time.Second)
	defer cancel()

	st, err := n.local.Status(ctx)
	n.mu.Lock()
	defer n.mu.Unlock()

	if err != nil {
		if n.closed || n.ctx.Err() != nil {
			n.lastStatus.State = "stopped"
			n.lastStatus.BackendState = "Stopped"
			return n.lastStatus
		}
		n.lastStatus.ErrorMessage = err.Error()
		return n.lastStatus
	}

	ev := n.buildStatusEventLocked(st)
	n.lastStatus = ev
	return ev
}

func (n *conduitNode) refreshAndEmit() {
	ev := n.refreshStatus()
	n.emitStatusSnapshot(ev)
}

func (n *conduitNode) recordError(msg string) {
	n.mu.Lock()
	n.lastErrMsg = msg
	ev := n.lastStatus
	ev.State = "error"
	ev.ErrorMessage = msg
	n.lastStatus = ev
	n.mu.Unlock()
	n.emitStatusSnapshot(ev)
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

	peers := make([]peerSnapshot, 0, len(st.Peer))
	for _, peer := range st.Peer {
		if peer == nil {
			continue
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
		Peers:          peers,
		ErrorMessage:   errMsg,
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

func (n *conduitNode) emitStatusSnapshot(ev statusEvent) {
	if n.emit == nil {
		return
	}
	raw, err := json.Marshal(ev)
	if err != nil {
		return
	}
	n.emit(string(raw))
}

func (n *conduitNode) statusJSON() string {
	ev := n.refreshStatus()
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
	return err
}

func (n *conduitNode) close() {
	n.mu.Lock()
	if n.closed {
		n.mu.Unlock()
		return
	}
	n.closed = true
	n.lastStatus.State = "stopped"
	n.lastStatus.BackendState = "Stopped"
	n.lastStatus.ProxyPort = 0
	n.lastStatus.ProxyUsername = ""
	n.lastStatus.ProxyPassword = ""
	n.lastStatus.AuthURL = ""
	stoppedEv := n.lastStatus
	n.mu.Unlock()

	n.cancel()
	_ = n.proxy.Close()
	_ = n.server.Close()
	if n.tempDir != "" {
		_ = os.RemoveAll(n.tempDir)
	}
	n.emitStatusSnapshot(stoppedEv)
}
