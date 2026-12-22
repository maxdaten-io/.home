# ToolHive spike on kind

Reproduces the spike in [`../toolhive-gke-plan.md`](../toolhive-gke-plan.md)
(section "Spike results"). Spike-only shortcuts: HTTP issuer on
`localhost:4483` (`insecureAllowHTTP`), a mock OIDC upstream with a throwaway
CA, a fake Picnic server, keystore password `changeit`. Never reuse these in
the cluster.

Run everything with a private kubeconfig and an explicit Docker context, so
neither `~/.kube/config` nor the active Docker context changes (bash):

```bash
export KUBECONFIG=$PWD/kubeconfig DOCKER_CONTEXT=colima   # the private colima profile
kind create cluster --config kind.yaml
kubectl create ns spike
helm install thv-crds oci://ghcr.io/stacklok/toolhive/toolhive-operator-crds --version 0.81.0 \
  -n toolhive-system --create-namespace
helm install thv oci://ghcr.io/stacklok/toolhive/toolhive-operator --version 0.81.0 -n toolhive-system \
  --set operator.rbac.scope=namespace --set "operator.rbac.allowedNamespaces={spike}" \
  --set operator.features.storageVersionMigrator=false --wait
```

Colima's default VM resolves names itself, but containers do not (CoreDNS
times out against `192.168.5.2`). Point the kind CoreDNS at public resolvers:
replace `forward . /etc/resolv.conf` with `forward . 1.1.1.1 8.8.8.8` in the
`coredns` ConfigMap and restart the deployment. `docker build` has the same
problem, so install the npm package on the host and copy it in:

```bash
mkdir -p img/app && cp fake-picnic.mjs img/app/ && cp Dockerfile.fake-picnic img/Dockerfile.fake
npm install --prefix img/app --omit=dev --ignore-scripts mcp-picnic@1.16.3   # brings the MCP SDK
docker build -f img/Dockerfile.fake -t local/fake-picnic:spike img
kind load docker-image local/fake-picnic:spike --name toolhive-spike
```

Secrets (generated per run, kept out of the repo):

```bash
mkdir -p secrets && cd secrets
openssl ecparam -name prime256v1 -genkey -noout | openssl pkcs8 -topk8 -nocrypt > signing.pem
openssl rand -base64 48 | tr -d '\n' > hmac; openssl rand -base64 32 | tr -d '\n' > redis
H=mock-oidc.spike.svc.cluster.local
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -days 7 -subj /CN=spike-ca
openssl req -newkey rsa:2048 -nodes -keyout tls.key -out tls.csr -subj /CN=$H
printf 'subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth\n' $H > ext.cnf
openssl x509 -req -in tls.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out tls.crt -days 7 -extfile ext.cnf
openssl pkcs12 -export -in tls.crt -inkey tls.key -certfile ca.crt -out mock.p12 -passout pass:changeit \
  -keypbe AES-256-CBC -certpbe AES-256-CBC -macalg sha256
cd ..
kubectl -n spike create secret generic vmcp-as-keys --from-file=signing.pem=secrets/signing.pem --from-file=hmac=secrets/hmac
kubectl -n spike create secret generic mcp-auth-redis --from-file=password=secrets/redis
kubectl -n spike create secret generic google-oauth --from-literal=client-secret=mock-secret
kubectl -n spike create secret generic mock-oidc-tls --from-file=mock.p12=secrets/mock.p12
kubectl -n spike create configmap upstream-ca --from-file=ca.crt=secrets/ca.crt
```

Use RSA for the CA: EC certs from LibreSSL's `-newkey ec` carry explicit curve
parameters, which both Java (mock server) and Go (ToolHive) reject.

Deploy and test:

```bash
kubectl -n spike apply -f infra.yaml -f toolhive.yaml
kubectl -n spike port-forward svc/vmcp-hub 4483:4483 &
kubectl -n spike port-forward svc/mock-oidc 8080:8080 &
RES=http://localhost:4483/mcp python3 -I client.py login owner@example.com owner.json
python3 -I client.py mcp owner.json        # 4 picnic + 2 context7 tools; forbidden calls 403
python3 -I client.py refresh owner.json
python3 -I client.py register https://antigravity.google/oauth-callback
```

`client.py` expects `secrets/ca.crt` next to it. Teardown:
`kind delete cluster --name toolhive-spike`.
