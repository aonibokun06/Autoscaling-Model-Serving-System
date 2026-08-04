# Build stage: compile a fully static binary so the runtime image needs no libc.
FROM golang:1.25 AS build

WORKDIR /src

# Copy manifests first so dependency download caches independently of source edits.
COPY go.mod go.sum ./
RUN go mod download

COPY main.go ./

# CGO_ENABLED=0 forces the pure-Go resolver and a static link, which is what
# lets the final image be distroless/static rather than a glibc base.
# -s -w strips the symbol table and DWARF info, worth several MB.
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/gateway .

# Runtime stage: no shell, no package manager, no libc. Just the binary.
FROM gcr.io/distroless/static-debian12:nonroot

COPY --from=build /out/gateway /gateway

# 65532 is distroless's "nonroot" user. Specified numerically, not by name:
# Kubernetes does not read the image's /etc/passwd, so a named user cannot be
# verified against runAsNonRoot and the pod fails with CreateContainerConfigError.
USER 65532:65532

EXPOSE 8080

ENTRYPOINT ["/gateway"]
