// Command gateway is the public entrypoint to the LLM serving platform.
//
// It authenticates callers by API key, enforces a per-key token bucket, and
// proxies inference requests to a vLLM server speaking the OpenAI-compatible
// completions API. Prometheus metrics are exposed on /metrics and drive the
// CPU-based HPA's sibling dashboards.

// Builds executable program
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
	"github.com/prometheus/client_golang/prometheus/promhttp"
	"golang.org/x/time/rate"
)

// Status labels applied to gateway_requests_total. Kept as constants so the
// label space stays closed and Prometheus cardinality stays predictable.
const (
	statusSuccess      = "success"
	statusError        = "error"
	statusRateLimited  = "rate_limited"
	statusUnauthorized = "unauthorized"
)

// clientUnknown labels metrics for requests that never resolved to a client,
// so an unauthenticated flood can't create unbounded label cardinality.
const clientUnknown = "unknown"

// The four numbers this gateway publishes about itself. Prometheus reads them
// off /metrics every few seconds and stores the history; Grafana graphs them,
// and the HPA uses them to decide when to add pods. Nothing here changes how a
// request is handled — this is purely the gateway reporting what it just did.
var (
	// Total requests handled, split by outcome and by which key called.
	requestsTotal = promauto.NewCounterVec(prometheus.CounterOpts{
		Name: "gateway_requests_total",
		Help: "Total gateway requests by outcome and calling client.",
	}, []string{"status", "client"})

	// How long requests took, sorted into the time buckets listed below.
	requestDuration = promauto.NewHistogramVec(prometheus.HistogramOpts{
		Name: "gateway_request_duration_seconds",
		Help: "End-to-end gateway request latency, including time spent in vLLM.",
		// Spans a CPU-only OPT-125M reply (~10ms) through a slow GPU
		// generation (~30s), so the same buckets work local and remote.
		Buckets: []float64{.005, .01, .025, .05, .1, .25, .5, 1, 2.5, 5, 10, 30},
	}, []string{"status"})

	// Just the rejected-for-going-too-fast requests, counted per caller.
	rateLimitedTotal = promauto.NewCounterVec(prometheus.CounterOpts{
		Name: "gateway_rate_limited_total",
		Help: "Requests rejected by the per-client token bucket.",
	}, []string{"client"})

	// How many requests are inside the gateway right now (goes up and down).
	activeRequests = promauto.NewGauge(prometheus.GaugeOpts{
		Name: "gateway_active_requests",
		Help: "Requests currently in flight through the gateway.",
	})
)

// client is a single authenticated caller and its request budget. Limiters are
// built once at startup and never added to, so the map needs no lock.
type client struct {
	name    string
	limiter *rate.Limiter
}

type config struct {
	port           string
	vllmURL        string
	model          string
	requestTimeout time.Duration
	maxConnAge     time.Duration
	clients        map[string]*client // api key -> client
}

// parseClients reads API_KEYS, a comma-separated list of
// name:key:requestsPerMinute:burst entries. Two keys with different budgets is
// the intended shape: a generous one for load tests, a tight one to
// demonstrate rejection on demand.
func parseClients(raw string) (map[string]*client, error) {
	clients := make(map[string]*client)
	for _, entry := range strings.Split(raw, ",") {
		entry = strings.TrimSpace(entry)
		if entry == "" {
			continue
		}
		parts := strings.Split(entry, ":")
		if len(parts) != 4 {
			return nil, fmt.Errorf("entry %q: want name:key:rpm:burst, got %d fields", entry, len(parts))
		}
		name, key := strings.TrimSpace(parts[0]), strings.TrimSpace(parts[1])
		if name == "" || key == "" {
			return nil, fmt.Errorf("entry %q: name and key must be non-empty", entry)
		}
		rpm, err := strconv.ParseFloat(strings.TrimSpace(parts[2]), 64)
		if err != nil || rpm <= 0 {
			return nil, fmt.Errorf("entry %q: rpm must be a positive number", entry)
		}
		burst, err := strconv.Atoi(strings.TrimSpace(parts[3]))
		if err != nil || burst <= 0 {
			return nil, fmt.Errorf("entry %q: burst must be a positive integer", entry)
		}
		if _, dup := clients[key]; dup {
			return nil, fmt.Errorf("entry %q: duplicate api key", entry)
		}
		clients[key] = &client{
			name:    name,
			limiter: rate.NewLimiter(rate.Limit(rpm/60.0), burst),
		}
		// Touch the label sets at startup so every client shows up in
		// Prometheus as a zero series instead of appearing mid-test.
		for _, s := range []string{statusSuccess, statusError, statusRateLimited} {
			requestsTotal.WithLabelValues(s, name)
		}
		rateLimitedTotal.WithLabelValues(name)
	}
	if len(clients) == 0 {
		return nil, fmt.Errorf("no clients configured")
	}
	return clients, nil
}

func loadConfig() (*config, error) {
	cfg := &config{
		port:    envOr("PORT", "8080"),
		vllmURL: strings.TrimRight(envOr("VLLM_URL", "http://localhost:8000"), "/"),
		model:   envOr("MODEL_NAME", "facebook/opt-125m"),
	}

	timeout, err := time.ParseDuration(envOr("REQUEST_TIMEOUT", "60s"))
	if err != nil {
		return nil, fmt.Errorf("REQUEST_TIMEOUT: %w", err)
	}
	cfg.requestTimeout = timeout

	cfg.maxConnAge, err = time.ParseDuration(envOr("MAX_CONN_AGE", "30s"))
	if err != nil || cfg.maxConnAge <= 0 {
		return nil, fmt.Errorf("MAX_CONN_AGE: must be a positive duration")
	}

	raw := os.Getenv("API_KEYS")
	if raw == "" {
		return nil, fmt.Errorf("API_KEYS is required (name:key:rpm:burst, comma-separated)")
	}
	cfg.clients, err = parseClients(raw)
	if err != nil {
		return nil, fmt.Errorf("API_KEYS: %w", err)
	}
	return cfg, nil
}

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

// generateRequest is the gateway's own request shape. It deliberately does not
// mirror the full OpenAI schema — the gateway owns which knobs callers get.
type generateRequest struct {
	Prompt      string   `json:"prompt" binding:"required"`
	MaxTokens   int      `json:"max_tokens"`
	Temperature *float64 `json:"temperature"`
	Stop        []string `json:"stop"`
}

type server struct {
	cfg  *config
	http *http.Client
}

// authenticate resolves the X-API-Key header to a configured client and stores
// it on the context for downstream handlers.
func (s *server) authenticate(c *gin.Context) {
	key := c.GetHeader("X-API-Key")
	cl, ok := s.cfg.clients[key]
	if !ok {
		requestsTotal.WithLabelValues(statusUnauthorized, clientUnknown).Inc()
		c.AbortWithStatusJSON(http.StatusUnauthorized, gin.H{
			"error": "invalid or missing X-API-Key header",
		})
		return
	}
	c.Set("client", cl)
	c.Next()
}

// rateLimit enforces the calling client's own token bucket.
//
// The bucket lives in this pod's memory, so once the HPA scales the deployment
// out each replica carries an independent bucket and the effective ceiling is
// roughly limit x replicas. That is acceptable here; a shared store or an
// ingress-level limiter is the production answer.
func (s *server) rateLimit(c *gin.Context) {
	cl := c.MustGet("client").(*client)
	if !cl.limiter.Allow() {
		requestsTotal.WithLabelValues(statusRateLimited, cl.name).Inc()
		rateLimitedTotal.WithLabelValues(cl.name).Inc()
		c.AbortWithStatusJSON(http.StatusTooManyRequests, gin.H{
			"error":  "rate limit exceeded",
			"client": cl.name,
		})
		return
	}
	c.Next()
}

// connStartKey stores, on every request's context, when its TCP connection was
// accepted. Set once per connection by http.Server.ConnContext.
type connStartKey struct{}

// capConnAge asks the client to reconnect once its connection is older than
// maxConnAge, by answering with "Connection: close" (net/http then closes the
// connection after this response).
//
// Without it, autoscaling adds pods that receive no traffic. kube-proxy picks
// a pod once per TCP connection, not per request, and HTTP clients reuse one
// keep-alive connection indefinitely. In a 20-user load test the HPA scaled
// to 4 replicas, but the 2 newest served zero requests: every client had
// connected while only 2 pods existed. Forcing a periodic reconnect gives
// kube-proxy a fresh choice, so new pods pick up load within maxConnAge.
func (s *server) capConnAge(c *gin.Context) {
	if start, ok := c.Request.Context().Value(connStartKey{}).(time.Time); ok &&
		time.Since(start) > s.cfg.maxConnAge {
		c.Header("Connection", "close")
	}
	c.Next()
}

func (s *server) health(c *gin.Context) {
	c.JSON(http.StatusOK, gin.H{"status": "ok"})
}

// generate proxies a completion request to vLLM and returns its response with
// the gateway's own measured latency attached.
func (s *server) generate(c *gin.Context) {
	cl := c.MustGet("client").(*client)

	activeRequests.Inc()
	defer activeRequests.Dec()
	start := time.Now()

	// observe records terminal metrics once the outcome is known. Auth and
	// rate-limit rejections never reach here, so they are counted in their
	// own middleware and excluded from the latency histogram on purpose.
	observe := func(status string) {
		requestsTotal.WithLabelValues(status, cl.name).Inc()
		requestDuration.WithLabelValues(status).Observe(time.Since(start).Seconds())
	}

	var req generateRequest
	if err := c.ShouldBindJSON(&req); err != nil {
		observe(statusError)
		c.JSON(http.StatusBadRequest, gin.H{"error": err.Error()})
		return
	}
	if req.MaxTokens <= 0 {
		req.MaxTokens = 64
	}

	upstream := map[string]any{
		"model":      s.cfg.model,
		"prompt":     req.Prompt,
		"max_tokens": req.MaxTokens,
	}
	if req.Temperature != nil {
		upstream["temperature"] = *req.Temperature
	}
	if len(req.Stop) > 0 {
		upstream["stop"] = req.Stop
	}

	body, err := json.Marshal(upstream)
	if err != nil {
		observe(statusError)
		c.JSON(http.StatusInternalServerError, gin.H{"error": "failed to encode upstream request"})
		return
	}

	// Bind the upstream call to the client's context so a hung vLLM can't
	// pin a goroutine after the caller has already walked away.
	httpReq, err := http.NewRequestWithContext(
		c.Request.Context(), http.MethodPost, s.cfg.vllmURL+"/v1/completions", bytes.NewReader(body))
	if err != nil {
		observe(statusError)
		c.JSON(http.StatusInternalServerError, gin.H{"error": "failed to build upstream request"})
		return
	}
	httpReq.Header.Set("Content-Type", "application/json")

	resp, err := s.http.Do(httpReq)
	if err != nil {
		observe(statusError)
		log.Printf("upstream error client=%s: %v", cl.name, err)
		c.JSON(http.StatusBadGateway, gin.H{"error": "inference backend unavailable"})
		return
	}
	defer resp.Body.Close()

	raw, err := io.ReadAll(resp.Body)
	if err != nil {
		observe(statusError)
		c.JSON(http.StatusBadGateway, gin.H{"error": "failed to read inference response"})
		return
	}

	if resp.StatusCode != http.StatusOK {
		observe(statusError)
		log.Printf("upstream status=%d client=%s body=%s", resp.StatusCode, cl.name, truncate(raw, 256))
		c.Data(resp.StatusCode, "application/json", raw)
		return
	}

	latency := time.Since(start)
	observe(statusSuccess)

	// Decode only to attach gateway metadata; if vLLM ever returns a shape we
	// can't parse, pass it through untouched rather than failing the caller.
	var payload map[string]any
	if err := json.Unmarshal(raw, &payload); err != nil {
		c.Data(http.StatusOK, "application/json", raw)
		return
	}
	payload["gateway"] = map[string]any{
		"latency_ms": latency.Milliseconds(),
		"client":     cl.name,
	}
	c.JSON(http.StatusOK, payload)
}

func truncate(b []byte, n int) string {
	if len(b) <= n {
		return string(b)
	}
	return string(b[:n]) + "..."
}

func main() {
	cfg, err := loadConfig()
	if err != nil {
		log.Fatalf("config: %v", err)
	}

	s := &server{
		cfg: cfg,
		// Raised from the default of 2 so a single gateway pod can hold
		// many concurrent connections to the one vLLM service without
		// tearing down and redialing on every request.
		http: &http.Client{
			Timeout: cfg.requestTimeout,
			Transport: &http.Transport{
				MaxIdleConns:        200,
				MaxIdleConnsPerHost: 200,
				IdleConnTimeout:     90 * time.Second,
			},
		},
	}

	if os.Getenv("GIN_MODE") == "" {
		gin.SetMode(gin.ReleaseMode)
	}
	r := gin.New()
	r.Use(gin.Recovery(), s.capConnAge)

	// Unauthenticated: kubelet probes /health, Prometheus scrapes /metrics.
	// Both are cluster-internal only; the Service exposes 8080 as a whole,
	// so nothing here should be considered private.
	r.GET("/health", s.health)
	r.GET("/metrics", gin.WrapH(promhttp.Handler()))

	api := r.Group("/", s.authenticate, s.rateLimit)
	api.POST("/generate", s.generate)

	names := make([]string, 0, len(cfg.clients))
	for _, cl := range cfg.clients {
		names = append(names, cl.name)
	}
	log.Printf("gateway listening on :%s vllm=%s model=%s clients=%s max_conn_age=%s",
		cfg.port, cfg.vllmURL, cfg.model, strings.Join(names, ","), cfg.maxConnAge)

	srv := &http.Server{
		Addr:    ":" + cfg.port,
		Handler: r,
		// Record when each connection was accepted, for capConnAge.
		ConnContext: func(ctx context.Context, _ net.Conn) context.Context {
			return context.WithValue(ctx, connStartKey{}, time.Now())
		},
	}
	if err := srv.ListenAndServe(); err != nil {
		log.Fatalf("server: %v", err)
	}
}
