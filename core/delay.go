package core

import (
	"context"
	"maps"
	"net"
	"net/netip"
	"net/url"
	"os"
	"slices"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/common/utils"
	"github.com/metacubex/mihomo/component/mmdb"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
)

const (
	delayTestConcurrency    = 50
	defaultTestURL          = "https://www.gstatic.com/generate_204"
	defaultDelayTestTimeout = 5 * time.Second
)

var (
	delayTestSlots     = make(slots, delayTestConcurrency)
	anyDelayTestStatus utils.IntRanges[uint16]

	testURL                 atomic.Pointer[string]
	missingDelayTestProxyAt atomic.Int64
)

func setTestURL(url string) {
	if url == "" {
		return
	}
	constant.DefaultTestURL = url
	testURL.Store(&url)
}

func currentTestURL() string {
	if url := testURL.Load(); url != nil && *url != "" {
		return *url
	}
	return defaultTestURL
}

const (
	delayTimedOut int32 = -1
	delayFailed   int32 = -2
)

func delayValue(delay uint16, timedOut bool) int32 {
	switch {
	case delay > 0:
		return int32(delay)
	case timedOut:
		return delayTimedOut
	default:
		return delayFailed
	}
}

// A name the tunnel does not know is what an apply that fell back to the
// default config looks like: every node of the profile fails its test. Say so
// once a second, not once per node, so the log names the real failure.
func reportMissingDelayTestProxy(name string) {
	now := time.Now().UnixNano()
	last := missingDelayTestProxyAt.Load()
	if last != 0 && now-last < int64(time.Second) {
		return
	}
	if !missingDelayTestProxyAt.CompareAndSwap(last, now) {
		return
	}
	logError("delay test: %q is not part of the applied config", name)
}

// A nil answer means the test never got a slot, which says nothing about the proxy.
func handleTestDelay(params *TestDelayParams) *Delay {
	url := params.TestUrl
	if url == "" {
		url = currentTestURL()
	}
	result := &Delay{Name: params.ProxyName, Url: url, Value: delayFailed}

	proxy := lookupProxy(params.ProxyName)
	if proxy == nil {
		reportMissingDelayTestProxy(params.ProxyName)
		return result
	}

	timeout, configured := configuredTestTimeout(proxy.Name(), url)
	if !configured {
		timeout = timeoutFromMillis(params.Timeout, defaultDelayTestTimeout)
	}
	if !delayTestSlots.acquireWithin(context.Background(), timeout) {
		return nil
	}
	defer delayTestSlots.release()

	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	statuses := anyDelayTestStatus
	if strings.HasPrefix(params.ProxyName, "ubq-") {
		statuses = utils.IntRanges[uint16]{utils.NewRange[uint16](200, 299)}
	}
	delay, err := proxy.URLTest(ctx, url, statuses)
	if err != nil {
		delay = 0
	}
	result.Value = delayValue(delay, ctx.Err() != nil)
	return result
}

func proxyEndpointCountry(ctx context.Context, server string) string {
	if _, err := os.Stat(constant.Path.MMDB()); err != nil {
		return ""
	}
	server = strings.Trim(strings.TrimSpace(server), "[]")
	if server == "" {
		return ""
	}
	address, err := netip.ParseAddr(server)
	if err != nil {
		lookup, cancel := context.WithTimeout(ctx, 600*time.Millisecond)
		defer cancel()
		address, err = resolver.ResolveIP(lookup, server)
		if err != nil {
			return ""
		}
	}
	address = address.Unmap()
	if !address.IsGlobalUnicast() || address.IsPrivate() || sharedAddressSpace.Contains(address) {
		return ""
	}
	for _, code := range mmdb.IPInstance().LookupCode(net.IP(address.AsSlice())) {
		if country := normalizeRegion(code); country != "" {
			return country
		}
	}
	return ""
}

type testTimeoutProvider interface {
	TestTimeout(url string) (time.Duration, bool)
}

// The longest stands, so no scheduled check passes a node the manual test fails.
func configuredTestTimeout(name, url string) (time.Duration, bool) {
	var longest time.Duration
	for _, pd := range tunnel.ProvidersSnapshot() {
		timed, ok := pd.(testTimeoutProvider)
		if !ok {
			continue
		}
		timeout, ok := timed.TestTimeout(url)
		if !ok || timeout <= longest {
			continue
		}
		if slices.ContainsFunc(pd.Proxies(), func(p constant.Proxy) bool { return p.Name() == name }) {
			longest = timeout
		}
	}
	return longest, longest > 0
}

const temporaryProxyPrefix = "__ubique_definition_test_"

var temporaryProxySequence atomic.Uint64

func handleTestProxyDefinition(params *TestProxyDefinitionParams) *Delay {
	name, _ := params.Definition["name"].(string)
	result := &Delay{Name: name, Url: params.TestURL, Value: delayFailed}
	target, err := url.Parse(params.TestURL)
	if err != nil || target.Scheme != "https" || target.Hostname() == "" || target.User != nil {
		return result
	}
	proxyType, _ := params.Definition["type"].(string)
	switch proxyType {
	case "ss", "ssr", "socks5", "http", "vmess", "vless", "snell", "trojan", "hysteria", "hysteria2", "tuic", "shadowquic", "gost-relay", "ssh", "mieru", "anytls", "sudoku", "masque", "trusttunnel":
	default:
		return result
	}
	for key, dialer := range params.Definition {
		if strings.EqualFold(strings.ReplaceAll(key, "_", "-"), "dialer-proxy") && dialer != nil {
			value, isString := dialer.(string)
			if !isString || value != "" {
				return result
			}
		}
	}
	if params.Timeout > 30000 {
		params.Timeout = 30000
	}
	if params.Timeout < 0 {
		return result
	}
	timeout := timeoutFromMillis(params.Timeout, defaultDelayTestTimeout)
	if timeout > 30*time.Second || timeout <= 0 {
		timeout = 30 * time.Second
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	if !delayTestSlots.acquire(ctx) {
		result.Value = delayTimedOut
		return result
	}
	defer delayTestSlots.release()
	definition := maps.Clone(params.Definition)
	definition["name"] = temporaryProxyPrefix + strconv.FormatUint(temporaryProxySequence.Add(1), 10)
	proxy, err := adapter.ParseProxy(definition)
	if err != nil {
		return result
	}
	defer proxy.Close()
	statuses := utils.IntRanges[uint16]{utils.NewRange[uint16](200, 299)}
	delay, err := proxy.URLTest(ctx, params.TestURL, statuses)
	if err != nil || !proxy.AliveForTestUrl(params.TestURL) {
		delay = 0
	}
	result.Value = delayValue(delay, ctx.Err() != nil)
	if server, ok := params.Definition["server"].(string); ok {
		result.Country = proxyEndpointCountry(ctx, server)
	}
	return result
}
