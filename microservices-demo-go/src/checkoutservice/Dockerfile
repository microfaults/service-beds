# Define a default value so it's not empty if the builder fails to provide it
ARG BUILDPLATFORM=linux/amd64

FROM --platform=$BUILDPLATFORM golang:1.27.4-alpine AS builder
ARG TARGETOS=linux
ARG TARGETARCH=amd64
WORKDIR /src

# restore dependencies
COPY go.mod go.sum ./
COPY . .

# Skaffold passes in debug-oriented compiler flags
ARG SKAFFOLD_GO_GCFLAGS
RUN GOOS=${TARGETOS} GOARCH=${TARGETARCH} CGO_ENABLED=0 go build -mod=vendor -ldflags="-s -w" -gcflags="${SKAFFOLD_GO_GCFLAGS}" -o /checkoutservice .

FROM alpine:3.24.4@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf

WORKDIR /src
COPY --from=builder /checkoutservice /src/checkoutservice

# Definition of this variable is used by 'skaffold debug' to identify a golang binary.
# Default behavior - a failure prints a stack trace for the current goroutine.
# See https://golang.org/pkg/runtime/
ENV GOTRACEBACK=single

# Environment variables for the service
ENV PORT=5050
ENV SHIPPING_SERVICE_ADDR=5051
ENV PRODUCT_CATALOG_SERVICE_ADDR=5052
ENV CART_SERVICE_ADDR=5053
ENV CURRENCY_SERVICE_ADDR=5054
ENV EMAIL_SERVICE_ADDR=5055
ENV PAYMENT_SERVICE_ADDR=5056
ENV KAFKA_BROKER_ADDR=""

EXPOSE 5050
ENTRYPOINT ["/src/checkoutservice"]
