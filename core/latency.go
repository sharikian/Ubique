package core

import (
	"context"
	"net/url"
	"strings"
	"time"
)

func handleProxyLatency(params TestDelayParams) int64 {
	target, err := url.Parse(params.TestUrl)
	if err != nil || target.Scheme != "https" || target.Hostname() == "" || target.User != nil ||
		(params.ProxyName != "DIRECT" && !strings.HasPrefix(params.ProxyName, "ubq-")) || lookupProxy(params.ProxyName) == nil {
		return int64(delayFailed)
	}
	timeout := timeoutFromMillis(params.Timeout, defaultDelayTestTimeout)
	timeout = min(timeout, 30*time.Second)
	result := runProbe(context.Background(), probeRequest{
		method: "HEAD", url: params.TestUrl, proxyName: params.ProxyName,
		timeout: timeout, noRedirect: true,
	})
	if result == nil || result.Error == probeErrorTimeout {
		return int64(delayTimedOut)
	}
	if result.Error != "" || result.StatusCode < 200 || result.StatusCode >= 300 {
		return int64(delayFailed)
	}
	return max(result.Delay, 1)
}
