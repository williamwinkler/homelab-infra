# Tikkit on Dokploy

Terraform creates the project and, for each of the two environments (production
at tikkit.life and [dev](#dev-environment) at dev.tikkit.life), one Docker-image
Application, runtime file mounts, and its HTTP routes. It does **not** deploy
TIKKIT. CI in the TIKKIT repo builds and pushes the image, then either calls the
application's deploy webhook or you click **Deploy** in Dokploy. Dokploy's
auto-deploy is on because the webhook answers 400 without it; nothing deploys
unless that webhook is called. Previews are disabled.

## Releasing

Every push to `main` in the TIKKIT repo tests, builds and pushes the image
`docker.io/williamwinkler/tikkit` (linux/amd64), which holds the API and the web
app. `scripts/docker-push.sh` there is the manual fallback.

The image is public. Dokploy 0.30 nevertheless requires registry
credentials for Docker-image apps, so Terraform passes the Docker Hub username
and a token with **Public Repo Read-only** scope (`TF_VAR_tikkit_registry_token`
in `.env`). That token ends up in the committed state; its scope makes it
useless beyond what anonymous pulls already allow. Never use a write token here. Each push updates `:latest` and also
writes the short commit SHA tag. Dokploy runs `docker pull` of `:latest` on every
**Deploy** and then force-updates the Swarm service, so a Deploy always picks up
the most recently pushed image. `https://tikkit.life/version.txt` shows the commit that runs.

## Architecture

```text
Browser HTTPS/WSS → Cloudflare Tunnel → Dokploy Traefik HTTP :80
  Host: tikkit.life
    everything → Phoenix :4000 (API and web app) → existing PostgreSQL

API → observability overlay → Alloy :4318 → Tempo / Prometheus
stdout → Alloy Docker discovery → Loki
container labels → Alloy cAdvisor → Prometheus
```

Dokploy's ordinary **Application** deployment itself uses Swarm: one replica and
start-first updates. Dokploy builds nothing, and no Compose stack is needed.

## First-time setup

1. Review `../common.tfvars`. The hostname is **tikkit.life**. This configuration
   targets the existing single Dokploy manager, where Alloy collects Docker logs
   and container metrics. It is not a multi-host storage configuration.
2. Inspect `dokploy-network` and `observability` on the server with
   `docker network inspect dokploy-network observability`. Both must be Swarm
   overlays. The latter already belongs to the monitoring deployment. If it is
   missing, use `ansible/playbooks/create_observability_network.yml` as described
   in the monitoring runbook. Terraform's `network_swarm` attaches existing
   networks; it does **not** create them. Create Tikkit's dedicated cluster overlay
   once using the included Ansible playbook:

   ```sh
   cd ansible
   ansible-playbook playbooks/create_tikkit_network.yml -i inventory --ask-become-pass
   ```

   First confirm `10.77.42.0/24` is unused by existing Docker networks and your
   LAN/VPN routes. Change `ansible/vars/tikkit.yml` if needed; Ansible and Terraform
   both read that file. Use an IPv4 `/24`. The playbook refuses an existing
   network with different settings and never deletes/replaces it. The cluster
   overlay is service-only and has no host-published ports. Changing its subnet
   later requires a deliberate network migration, not an ordinary app rollout.
3. Confirm the existing PostgreSQL endpoint is reachable by containers. A Dokploy
   database normally uses its internal service hostname on `dokploy-network`.
   For a database on another overlay, list that existing network in
   `tikkit.database_networks`. Do not use `localhost` in `DATABASE_URL` and do not
   publish PostgreSQL/EPMD/distribution/OTLP ports. Use a dedicated database with
   permission to run Tikkit's migrations; allow at least two pools of 10 API
   connections plus migration/admin headroom during updates.
4. Prepare Terraform locally:

   ```sh
   cd terraform/dokploy
   cp .env.example .env  # only if .env does not already exist
   # Put the Dokploy API key in .env; do not commit it.
   set -a; . ./.env; set +a
   terraform init
   terraform plan -var-file=common.tfvars
   terraform apply -var-file=common.tfvars
   terraform output tikkit_deployment
   ```

   Review the whole plan, including the existing monitoring resources. Keep the
   repository's pull/apply/commit-state workflow. No Tikkit deployment is triggered
   by creation, domain updates, or image pushes.
5. In the **TIKKIT project's shared variables** (project level), save these six
   values, using `KEY=value` syntax without `export`:

   | Variable | Value |
   | --- | --- |
   | `DATABASE_URL` | `ecto://USER:URL_ENCODED_PASSWORD@HOST:5432/DATABASE` for the existing database |
   | `SECRET_KEY_BASE` | Long random secret; preserve between versions |
   | `TOKEN_SIGNING_SECRET` | Separate long random secret; preserve between versions |
   | `RELEASE_COOKIE` | Separate random Erlang cookie, identical for overlapping tasks |
   | `GOOGLE_CLIENT_ID` | Google OAuth client ID |
   | `GOOGLE_CLIENT_SECRET` | Google OAuth client secret |

   Generate each random secret separately with `openssl rand -hex 64` or the
   app's `mix phx.gen.secret`. Configure Google's authorized redirect URI as
   `https://tikkit.life/api/auth/user/google/callback`.

   Terraform sets `PHX_HOST=tikkit.life`, `WEB_URL=https://tikkit.life`, that
   callback URI, port 4000, pool size 10, release distribution, DNS discovery,
   and OTel settings. `/app/bin/server` enables Phoenix and runs migrations.
   `RELEASE_NODE` is generated for each task; never enter a fixed value in the UI.

   **Keep credentials in shared variables.** Application environment fields
   contain `${{project.NAME}}` references. Provider 0.8.0 reads application
   env into state, but its project/environment resources do not manage shared
   variable contents. Pasting credentials into the app editor would put them in
   this repo's committed state on refresh. `sensitive` or `ignore_changes` would
   not prevent that. Recheck this behavior before upgrading the provider.
6. In the existing Cloudflare Tunnel public hostname for `tikkit.life`, point
   the origin at **Traefik port 80**, retaining `Host: tikkit.life`. For a
   host-installed tunnel that is typically `http://localhost:80`. The existing
   `network-cloudflared` tunnel runs with host networking and already maps
   `tikkit.life` to `http://127.0.0.1:80` (Traefik); nothing to change there. Do not route directly to the container or Dokploy's
   management port 3000. Keep public HTTPS enabled, enable WebSockets, and bypass
   Cloudflare caching for `/api*` and `/socket*`. No Dokploy certificate or HTTPS
   redirect is needed on this HTTP origin.
7. Check **api → Domains**: `/`, `/api`, `/socket`, `/mcp` and the two
   `/.well-known` paths, port 4000, HTTPS off, **Strip Path off**, and no added
   internal prefix.
8. Click **Deploy** on **api** and wait for healthy.
   Verify the checks below before treating the deployment as ready.

## Dev environment

The `dev` environment in the same Dokploy project runs the image tag `:dev` at
**dev.tikkit.life**, from the same definition as production
(`local.tikkit_envs` in `../tikkit.tf`). It has its own database and secrets,
1 CPU and 768 MiB, a pool of 5 connections, no email and no deleting of inactive
accounts. Its telemetry carries `deployment.environment.name=dev`.

It shares the `tikkit-cluster` overlay with production but never joins its
cluster: its alias is `tikkit-api-dev-cluster`, so each side's DNS lookup finds
only its own tasks, and its `RELEASE_COOKIE` is different, so a connection
would be refused anyway.

**dev.tikkit.life is public.** Anyone with a Google account can sign in and
create an organization there, as on production. Keep real data out of it.

Set it up once, in this order. The application must not be deployed before
step 2: a deploy fails while a `${{environment.NAME}}` reference has no value.

1. Create the database user and database on the existing PostgreSQL instance,
   as a superuser. Pick a password without characters that need URL encoding
   (`openssl rand -hex 24`):

   ```sql
   CREATE ROLE tikkit_dev LOGIN PASSWORD '<password>';
   CREATE DATABASE tikkit_dev OWNER tikkit_dev;
   -- Every role may connect to every database by default. Close both.
   REVOKE CONNECT ON DATABASE tikkit_dev FROM PUBLIC;
   REVOKE CONNECT ON DATABASE <production database> FROM PUBLIC;
   ```

   The production database is the last part of the project's `DATABASE_URL`;
   `\l` lists the databases with their owners. A database's owner can still
   connect after the `REVOKE`. If the production user is **not** the owner of
   its database, first run
   `GRANT CONNECT ON DATABASE <production database> TO <production user>;`, or
   production loses its database. The same goes for any other role that reads
   it, such as a metrics exporter. `tikkit_dev` owns its database, which is
   enough to run the migrations, `citext` included.
2. After `terraform apply`, open **TIKKIT → dev → Environment Variables** in
   Dokploy (the environment's own variables, not the project's shared ones and
   not the application's) and save these five:

   | Variable | Value |
   | --- | --- |
   | `DATABASE_URL` | `ecto://tikkit_dev:<password>@HOST:5432/tikkit_dev`, with production's `HOST` |
   | `SECRET_KEY_BASE` | `openssl rand -hex 64` |
   | `TOKEN_SIGNING_SECRET` | `openssl rand -hex 64`, a separate one |
   | `ENCRYPTION_KEY` | `openssl rand -base64 32` (base64 of 32 bytes) |
   | `RELEASE_COOKIE` | `openssl rand -hex 32`, never production's |

   Generate every value anew; none may be copied from production. The Google
   client ID and secret are the project's shared ones.
3. In the Google OAuth client, add the authorized redirect URI
   `https://dev.tikkit.life/api/auth/user/google/callback`.
4. In the Cloudflare Tunnel, add the public hostname `dev.tikkit.life` with the
   same origin as `tikkit.life` (`http://127.0.0.1:80`, Traefik), WebSockets
   enabled, and the same cache bypass for `/api*` and `/socket*`.
5. Copy the webhook address from **dev → api → Deployments** (the webhook URL
   shown there) into the TIKKIT repo's secret `DEV_DEPLOY_WEBHOOK_URL`, and set
   its variable `DEV_WEB_URL` to `https://dev.tikkit.life`. It is a different
   address from production's. Like production's it is on Dokploy's own port,
   which CI reaches over Tailscale.
6. Deploy a branch: in the TIKKIT repo run the CI/CD workflow by hand on it
   (Actions → CI/CD → Run workflow, or `gh workflow run ci-cd.yml --ref
   <branch>`). It pushes the `:dev` image and deploys it; `main` is a good
   first one. Then check `curl -i https://dev.tikkit.life/api/health` (204)
   and `https://dev.tikkit.life/version.txt`.

Any branch can be deployed this way, and the last one run is what dev shows.

**Resetting the dev database.** A branch deployed earlier can leave
migrations in the database that the next branch's image doesn't know, and
startup can then fail. Dev data is disposable: stop **dev → api**, then as a superuser

```sql
DROP DATABASE tikkit_dev WITH (FORCE);
CREATE DATABASE tikkit_dev OWNER tikkit_dev;
REVOKE CONNECT ON DATABASE tikkit_dev FROM PUBLIC;
```

and click **Deploy**. The user, its password and the Dokploy variables stay as
they are. Everyone signs in again to an empty TIKKIT.

Wherever the rest of this document says `tikkit-api-cluster` or
`production`, dev has `tikkit-api-dev-cluster` and `dev`.
`terraform output tikkit_deployment` lists both environments.

## Swarm settings and provider support

The pinned `ahmedali6/dokploy` **0.8.0** accepts the `*_swarm` attributes but
never sends them to Dokploy. `terraform_data.tikkit_swarm` therefore posts the
settings from `local.tikkit_swarm` to Dokploy's `application.update` API (with
`curl`, using the Dokploy API key) whenever they change. The app resources repeat
the same values, so a refresh shows drift if Dokploy's stored settings differ.
No manual Swarm edits are required; a changed setting reaches containers on the
next Deploy. To inspect or reproduce
them in the UI, open **api → Advanced → Cluster Settings → Swarm Settings**:

| UI setting | Terraform configuration |
| --- | --- |
| Replicas | `1`; no separate Mode override |
| Network | JSON array of `{"Target":"dokploy-network"}`, `{"Target":"observability"}`, `{"Target":"tikkit-cluster","Aliases":["tikkit-api-cluster"]}` and any database overlays |
| Placement | `{"Constraints":["node.role == manager"]}` |
| Update Config | `{"Parallelism":1,"Order":"start-first","FailureAction":"pause","Monitor":180000000000,"MaxFailureRatio":0}` |
| Rollback Config | Same as Update Config; relevant only when deliberately rolling back a service spec |
| Restart Policy | `{"Condition":"any","Delay":5000000000}` |
| Stop Grace Period | `60000000000` (60 seconds) |
| Health Check | `Test: ["CMD","/bin/sh","/app/dokploy/healthcheck.sh"]`, Interval `10000000000`, Timeout `8000000000`, StartPeriod `120000000000`, Retries `3` |
| Labels | `service.name=tikkit-api`, `deployment.environment.name=production` |

Times in these JSON fields are **nanoseconds**. The runtime files under this
directory are Terraform-managed Dokploy file mounts at `/app/dokploy/`.
The command override is `/bin/sh /app/dokploy/start.sh`.
After changing settings, click **Deploy/Redeploy** to apply them to containers.
Do not use **Stop** followed by **Start** for an ordinary API update.

**Check deletions in Dokploy.** Removing an application and its domain here once
reported "Destruction complete" and dropped both from the state, while Dokploy kept
them running and routed. After removing anything, confirm in Dokploy that it is
gone, and delete it there if not.

## Clustering and rollout behavior

`DNS_CLUSTER_QUERY=tasks.tikkit-api-cluster` uses an alias assigned **only** on
`tikkit-cluster`. It resolves individual task IPs, not the load-balancer VIP.
`RELEASE_DISTRIBUTION=name` and a shared `RELEASE_COOKIE` enable distributed
Erlang. The startup mount selects its local address on the explicit cluster
subnet and starts `tikkit@<cluster-IP>`.
This matters because the API joins multiple overlays; choosing the first result
of `hostname -i` could select an address that DNSCluster does not advertise.
Swarm publishes task DNS only after health succeeds, so startup must not wait
for its own DNS record. The subnet lets it select an IP before publication.

The healthcheck verifies the existing `/api/health` endpoint (including its
database query). Before its first success it also checks the running node's
identity, connects to already-healthy DNS-discovered peers, and checks Phoenix PubSub membership
in both directions. This check matches Tikkit's current default PG2 adapter and
single PubSub pool partition. Revisit it if that application configuration changes.
An absent DNS record is valid on the very first deployment. Subsequent checks
remain HTTP/database checks, so an old task's departure cannot
make the surviving task unhealthy. The readiness marker is reset on startup.

Swarm starts the replacement before retiring the old healthy task. Neither
`Monitor` nor `StopGracePeriod` reserves a fixed two-container overlap: monitoring
observes failures and grace time is the maximum allowed shutdown time. Health
checks and DNS membership do not prove every possible realtime event is delivered.
WebSockets on the old task eventually close; clients reconnect, resubscribe, and
resync their caches. Phoenix PubSub is transient, with no replay or socket handoff.

The existing release script runs database migrations **before** starting Phoenix.
Use backward-compatible expand/contract migrations, since the old version still
serves traffic against the migrated database. Failed migrations fail startup.
Swarm rollback does not undo migrations. Releases reuse `:latest`,
so rolling back a previous service specification may select the new image again.
For this reason failed updates **pause**, rather than promise automatic image
rollback. For recovery, re-point `:latest` at a known-good SHA tag
(`docker buildx imagetools create -t williamwinkler/tikkit:latest
williamwinkler/tikkit:<sha>`) and click Deploy. Do not stop a still-healthy old task while diagnosing a
replacement startup failure. Deploying SHA tags instead of `:latest` would make Swarm rollback meaningful.
Every recovery also needs a schema compatible with the old application version.

## Monitoring and verification

The API sends OTLP/HTTP protobuf to `http://alloy:4318`, with
`service.name=tikkit-api`, `service.namespace=tikkit`, and
`deployment.environment.name=production`. Its existing instrumentation supplies
request/database/Ash spans and BEAM/application metrics. JSON logs go to stdout;
Alloy collects them through Docker and correlates trace IDs with Tempo.
There is no second OTLP log exporter to duplicate those logs.

The web app has no browser/RUM tracing: do not expect frontend page-load or
JavaScript-error panels.

After deployment:

1. `curl -i https://tikkit.life/api/health` must return **204**, and a deep SPA
   link must return the application. Verify Google login and a **101** WebSocket
   handshake for `/socket/websocket` in browser developer tools.
2. On the server, use the API service name from `terraform output`:

   ```sh
   docker service inspect API_SERVICE --format '{{json .Spec.UpdateConfig}}'
   docker service inspect API_SERVICE --format '{{json .Spec.TaskTemplate.Networks}}'
   docker service ps API_SERVICE --no-trunc
   docker ps --filter label=com.docker.swarm.service.name=API_SERVICE
   ```

   In an API container's Dokploy terminal:

   ```sh
   echo "$DNS_CLUSTER_QUERY"  # tasks.tikkit-api-cluster
   getent ahostsv4 "$DNS_CLUSTER_QUERY"
   export RELEASE_NODE="$(cat /tmp/tikkit-release-node)"
   /app/bin/tikkit rpc 'IO.inspect({Node.self(), Node.list()})'
   /app/bin/tikkit rpc 'Code.eval_file("/app/dokploy/cluster_ready.exs")'
   ```

   One task normally has no peers. During an update, each task must see the
   other as `tikkit@<IP>`. Do not dump the full service/container environment.
3. Keep two authenticated browser sessions open on the same project, make
   changes during **api → Deploy**, and check realtime delivery, reconnect and
   resync. Verify both peers while two tasks overlap; if the window is too short,
   temporarily use two replicas in a staging copy for a deterministic PubSub
   check. After production settles, confirm exactly one healthy API replica.
4. Generate API traffic and wait a few collection intervals. In Grafana's
   **TIKKIT** folder select **production**; inspect request counts, database/BEAM
   metrics, and traces. In Explore query:

   ```logql
   {service_name="tikkit-api", deployment_environment="production"}
   ```

   For container metrics, use
   `container_memory_working_set_bytes{service_name="tikkit-api",deployment_environment="production"}`.
   Follow an API log's trace link to Tempo. Missing traffic produces empty
   request panels; it is not evidence that telemetry delivery works.

## Local validation

```sh
terraform -chdir=terraform/dokploy fmt -check
terraform -chdir=terraform/dokploy validate
python3 -m unittest discover -s terraform/dokploy/tikkit -p 'test_*.py'
python3 -m unittest discover -s stacks/monitoring -p test_validate.py
python3 stacks/monitoring/validate.py  # requires running Docker and pinned images
```

These checks do not replace the live rollout/PubSub and telemetry checks above.

With Elixir/OTP and the sibling Tikkit API's compiled `phoenix_pubsub` dependency
available, this standalone test checks initial boot without task DNS, peer
readiness, bidirectional membership, an actual cross-node PubSub broadcast, and
rejection of an incorrect release identity. It uses two ephemeral local nodes,
no database, and a test-only cookie:

```sh
elixir --name tikkit-readiness-test@127.0.0.1 --cookie local-test-only \
  --erl '-kernel inet_dist_use_interface {127,0,0,1}' \
  terraform/dokploy/tikkit/test_cluster.exs
```

Set `PUBSUB_EBIN` to the compiled dependency directory if the sibling repo is
elsewhere. This tests Erlang/PubSub behavior, not Docker's overlay or rolling
update scheduler. The test node name `tikkit@127.0.0.1` must be free locally.

## References

- [Pinned provider Application schema](https://github.com/AhmedAli6/terraform-provider-dokploy/blob/v0.8.0/docs/resources/application.md)
- [Pinned provider domain schema](https://github.com/AhmedAli6/terraform-provider-dokploy/blob/v0.8.0/docs/resources/domain.md)
- [Dokploy advanced/Swarm settings](https://docs.dokploy.com/docs/core/applications/advanced)
- [Dokploy shared and environment-level variable references](https://docs.dokploy.com/docs/core/variables)
- [Dokploy deploy webhook, refused while auto-deploy is off](https://github.com/Dokploy/dokploy/blob/v0.30.0/apps/dokploy/pages/api/deploy/%5BrefreshToken%5D.ts)
- [Docker Swarm health and service binding](https://github.com/moby/moby/blob/master/daemon/cluster/executor/container/controller.go)
- [DNSCluster discovery and node names](https://hexdocs.pm/dns_cluster/DNSCluster.html)
- [Monitoring runbook](../../../../stacks/monitoring/README.md)
