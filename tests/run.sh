#!/usr/bin/env bash

set -euo pipefail

image="${IMAGE:-wodby/edge-alpine:latest}"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/edge-alpine-test.XXXXXX")"
container="edge-alpine-test-$$"
render_etcd="${container}-render-etcd"

cleanup() {
    status=$?
    if [[ "${status}" -ne 0 ]]; then
        docker logs "${container}" 2>/dev/null || true
    fi
    docker rm -f "${container}" >/dev/null 2>&1 || true
    docker rm -f "${render_etcd}" >/dev/null 2>&1 || true
    # Edge's cron runs default_cert_create every 10 minutes, and its lego run
    # leaves root-owned account data in the mounted directory.
    docker run --rm -v "${test_root}:/test-root" --entrypoint /bin/sh "${image}" \
        -c 'rm -rf /test-root/edge' >/dev/null 2>&1 || true
    rm -rf "${test_root}"
    exit "${status}"
}
trap cleanup EXIT

mkdir -p "${test_root}/edge/certificates"

# Keep the runtime test quick while still exercising the persisted-DH-parameter path.
docker run --rm \
    --entrypoint /usr/bin/openssl \
    -v "${test_root}/edge:/edge" \
    "${image}" \
    dhparam -dsaparam -out /edge/dhparam.pem 2048 >/dev/null 2>&1

docker run --rm --entrypoint /opt/wodby/tools/bin/confd "${image}" -version | grep -F 'confd'
docker run -d \
    --name "${render_etcd}" \
    quay.io/coreos/etcd:v3.6.14 \
    /usr/local/bin/etcd \
    --listen-client-urls=http://0.0.0.0:2379 \
    --advertise-client-urls=http://127.0.0.1:2379 >/dev/null
for _ in $(seq 1 15); do
    docker exec "${render_etcd}" /usr/local/bin/etcdctl endpoint health >/dev/null 2>&1 && break
    sleep 1
done
docker exec "${render_etcd}" /usr/local/bin/etcdctl put \
    /wodby/services/edge/http/service.dev.example.test \
    '{"proxy_proto":"http","proxy_addr":"127.0.0.1","proxy_port":8080,"ssl":true,"ssl_required":false,"cert_domain":"dev.example.test","maintenance":false,"no_robots":true,"hsts":false}' >/dev/null
docker run --rm \
    --network "container:${render_etcd}" \
    --entrypoint /bin/sh \
    -v "${repo_root}/tests/confd-render:/tmp/confd:ro" \
    "${image}" \
    -c '/opt/wodby/tools/bin/confd -onetime -sync-only -backend etcdv3 -node http://127.0.0.1:2379 -confdir /tmp/confd && grep -F "/mnt/containers/edge/certificates/dev.example.test.crt;" /tmp/nginx.conf && grep -F "ssl_ecdh_curve X25519MLKEM768:X25519:prime256v1:secp384r1;" /tmp/nginx.conf'
docker rm -f "${render_etcd}" >/dev/null

docker run -d \
    --name "${container}" \
    -e WODBY_BASE_DOMAIN=example.test \
    -e WODBY_NODE_UUID=test-node \
    -p 127.0.0.1::80 \
    -p 127.0.0.1::443 \
    -v "${repo_root}/tests/confd:/opt/wodby/tools/bin/confd:ro" \
    -v "${repo_root}/tests/http-server:/usr/local/bin/test-http-server:ro" \
    -v "${test_root}/edge:/mnt/containers/edge" \
    "${image}" >/dev/null

http_port="$(docker port "${container}" 80/tcp | sed -E 's/.*:([0-9]+)$/\1/' | head -n 1)"
https_port="$(docker port "${container}" 443/tcp | sed -E 's/.*:([0-9]+)$/\1/' | head -n 1)"

http_status=""
for _ in $(seq 1 30); do
    if [[ "$(docker inspect -f '{{.State.Running}}' "${container}")" != "true" ]]; then
        echo "edge container stopped during startup" >&2
        exit 1
    fi

    http_status="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${http_port}/" || true)"
    [[ "${http_status}" == "503" ]] && break
    sleep 1
done

[[ "${http_status}" == "503" ]]
[[ "$(curl -ksS -o /dev/null -w '%{http_code}' "https://127.0.0.1:${https_port}/")" == "503" ]]

# Prints the TLS handshake summary of a connection to Edge made with the given
# s_client options.
tls_handshake() {
    docker exec "${container}" /bin/sh -c "openssl s_client -connect 127.0.0.1:443 -servername example.test $* </dev/null 2>&1"
}

# A client that offers the hybrid post-quantum group gets it, and one that
# offers only that group still connects. Clients without it, and TLS 1.2
# clients, keep the classical curves.
tls_handshake -tls1_3 -groups X25519MLKEM768:X25519 | grep -F 'Negotiated TLS1.3 group: X25519MLKEM768' >/dev/null
tls_handshake -tls1_3 -groups X25519MLKEM768 | grep -F 'Negotiated TLS1.3 group: X25519MLKEM768' >/dev/null
tls_handshake -tls1_3 -groups X25519 | grep -E '^Peer Temp Key: X25519,' >/dev/null
tls_handshake -tls1_3 -groups secp384r1 | grep -E '^Peer Temp Key: ECDH, secp384r1,' >/dev/null
tls_handshake -tls1_2 | grep -E '^Peer Temp Key: X25519,' >/dev/null

docker exec "${container}" /usr/sbin/nginx -t
docker exec "${container}" /usr/sbin/nginx -v
docker exec "${container}" /opt/wodby/bin/lego --version | grep -F 'lego version v5.'
docker exec "${container}" /bin/sh -c 'test "$(cat /proc/1/comm)" = s6-svscan'
docker exec "${container}" /bin/sh -c 'pidof nginx >/dev/null && pidof crond >/dev/null'
docker exec "${container}" /bin/sh -c 'test -x /command/with-contenv'
docker exec "${container}" grep -F '/command/with-contenv /opt/bin/default_cert_create' /etc/crontabs/root >/dev/null
docker exec "${container}" grep -F '10 3 * * * /command/with-contenv /opt/bin/default_cert_renew --random-delay' /etc/crontabs/root >/dev/null
# The scheduled renewal must stay off the top of the hour.
docker exec "${container}" /bin/sh -c '! grep -E "^0 [0-9*]+ .*default_cert_renew" /etc/crontabs/root'
docker exec "${container}" /bin/bash -n /opt/bin/default_cert_renew
docker exec "${container}" /bin/sh -c "ps | grep -q '[c]onfd .*etcdv3.*2379.*watch'"
docker exec "${container}" /bin/sh -c '! apk info -e curl && ! apk info -e libcurl && ! apk info -e tar && ! apk info -e wget && ! apk info -e unzip'
docker exec "${container}" /bin/sh -n /opt/bin/lego-dns-callback
docker exec "${container}" grep -F 'cert_domain' /etc/confd/templates/nginx.conf.tmpl >/dev/null

docker exec -d "${container}" /bin/busybox nc -l -p 18080 -e /usr/local/bin/test-http-server
sleep 1
docker exec "${container}" /bin/sh -c '. /etc/wodby/functions; etcd="http://127.0.0.1:18080"; etcd_put test test-payload'
docker exec "${container}" /bin/sh -c 'test "$(cat /tmp/test-http-request)" = "POST /v3/kv/put HTTP/1.1"'
docker exec "${container}" /bin/sh -c 'test "$(cat /tmp/test-http-body)" = "{\"key\":\"L3Rlc3Q=\",\"value\":\"dGVzdC1wYXlsb2Fk\"}"'

docker exec -d "${container}" /bin/busybox nc -l -p 18081 -e /usr/local/bin/test-http-server
sleep 1
docker exec \
    -e dns_callback_url=http://127.0.0.1:18081 \
    -e dns_callback_token=test-token \
    "${container}" \
    /opt/bin/lego-dns-callback \
    present _acme-challenge.dev.example.test exampleChallengeValue123
docker exec "${container}" /bin/sh -c 'test "$(cat /tmp/test-http-body)" = "{\"token\":\"test-token\",\"action\":\"present\",\"fqdn\":\"_acme-challenge.dev.example.test\",\"value\":\"exampleChallengeValue123\"}"'

# answer() must send valid JSON to the Agent whether the result is one line or several.
check_answer() {
    local errno="$1" result="$2" message
    docker exec -d "${container}" /bin/sh -c '/bin/busybox nc -l -p 18082 >/tmp/test-iaas-message'
    sleep 1
    docker exec -e errno="${errno}" -e result="${result}" "${container}" /bin/sh -c '
        . /etc/wodby/config
        . /etc/wodby/functions
        log() { :; }
        backend_host=127.0.0.1
        backend_port=18082
        is_backend=0
        state_uuid=test-state
        (answer) || true'
    message="$(docker exec "${container}" cat /tmp/test-iaas-message)"
    EXPECTED_ERRNO="${errno}" EXPECTED_RESULT="${result}" python3 -c '
import json, os, sys
message = json.loads(sys.argv[1])
assert message["state_uuid"] == "test-state", message
if os.environ["EXPECTED_ERRNO"] == "0":
    actual = message["result"]
else:
    assert message["error"]["errno"] == os.environ["EXPECTED_ERRNO"], message
    actual = message["error"]["message"]
assert actual == os.environ["EXPECTED_RESULT"], (actual, os.environ["EXPECTED_RESULT"])
' "${message}"
}

check_answer 1 "Could not create client: get directory at 'https://acme-v02.api.letsencrypt.org/directory': Get \"https://acme-v02.api.letsencrypt.org/directory\": dial tcp: i/o timeout"
check_answer 0 "$(printf 'line \\ one\nline "two"\ttab 100%% a;b&c+d')"
