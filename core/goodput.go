package core

import (
	"context"
	"net/url"
	"strings"
	"time"
)

const goodputSampleSize = 128 * 1024
const goodputURL = "https://speed.cloudflare.com/__down?bytes=131072"

type GoodputParams struct {
	ProxyName string `json:"proxy-name"`
}

func handleProxyLatency(params TestDelayParams) int64 {
	target, err := url.Parse(params.TestUrl)
	if err != nil || target.Scheme != "https" || target.Hostname() == "" || target.User != nil ||
		!strings.HasPrefix(params.ProxyName, "ubq-") || lookupProxy(params.ProxyName) == nil {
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

func handleProxyGoodput(params GoodputParams) int64 {
	if !strings.HasPrefix(params.ProxyName, "ubq-") || lookupProxy(params.ProxyName) == nil {
		return 0
	}
	result := runProbe(context.Background(), probeRequest{
		url: goodputURL, proxyName: params.ProxyName,
		headers: map[string]string{"Accept-Encoding": "identity", "Cache-Control": "no-cache"},
		timeout: 5 * time.Second, maxBody: goodputSampleSize, noRedirect: true,
	})
	if result == nil || result.Error != "" || result.StatusCode != 200 ||
		len(result.Body) != goodputSampleSize || result.transferDuration <= 0 {
		return 0
	}
	return int64(float64(goodputSampleSize) / max(result.transferDuration.Seconds(), 0.001))
}
