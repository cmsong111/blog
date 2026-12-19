---
title: "Kubernetes GitOps delivery and drift healing with Argo CD"
description: "Install Argo CD on a 3-node kind cluster, sync an Application declaratively, and verify selfHeal reverting manual kubectl scale drift in seconds."
date: 2026-12-19 09:00:00 +0900
tags: [kubernetes, ci-cd, git, automation]
alt_url: /posts/kubernetes-argocd-gitops-drift-self-heal/
mermaid: true
---

> Pushing manifests from CI pipelines with `kubectl apply` leaves production clusters exposed to configuration drift the moment an engineer runs an urgent `kubectl edit` or `kubectl scale` during an incident. Installing **Argo CD** on a 3-node `kind` cluster lets you test pull-based GitOps synchronization and watch `selfHeal` automatically revert unauthorized cluster changes in seconds.

> All installation outputs, CRD checks, `Application` syncs, and `selfHeal` drift recovery steps below were verified on `kind v0.33.0`, `Kubernetes v1.37.0` (`containerd://2.3.4`), `Helm v4.3.2`, and `argo/argo-cd` chart `10.20.12` (app `v3.6.6`).
{: .prompt-info }

## Why push-based kubectl apply drifts in production

Traditional push-based CI/CD (GitHub Actions, GitLab CI, or Jenkins invoking `kubectl apply` or `helm upgrade` at the end of a build job) works early on, then runs into three structural limits as clusters and teams grow:

1. **Cluster write credentials live outside the cluster**: External CI runners require a `kubeconfig` or privileged service-account token to mutate workloads. A compromised CI runner or leaked secret immediately puts the production cluster at risk.
2. **Zero drift detection after deployment**: Once a pipeline finishes green, manual hotfixes via `kubectl edit` or `kubectl scale` silently diverge from Git. Your repository stops representing what is actually running until a future deploy unexpectedly overwrites the hotfix.
3. **Broken audit trail**: Reconstructing who changed a `ConfigMap`, lowered a resource limit, or scaled a Deployment during an outage becomes guesswork when live mutations bypass pull requests.

**Argo CD** flips the deployment direction by running a pull-based reconciliation controller **inside** the cluster. It continuously pulls desired manifests from Git, diffs them against the live Kubernetes API state, flags any discrepancy as `OutOfSync`, and—when automated sync is enabled—heals the cluster back to Git automatically.

```mermaid
flowchart TD
    Git["Git repository<br/>(Kustomize / Helm / plain YAML)"] -->|"1. Pull & render"| Repo["argocd-repo-server"]
    Repo -->|"2. Desired State"| Ctrl["argocd-application-controller"]
    Ctrl <-->|"3. Diff against Live State"| API["Kubernetes API Server"]
    Ctrl -->|"4. Auto-sync on OutOfSync<br/>(prune + selfHeal)"| API
    UI["argocd-server (UI / CLI / gRPC)"] --- Ctrl
```

## Installing Argo CD on kind and inspecting CRDs

For a lightweight local lab on `kind`, disable HA Redis, Dex (OIDC), Notifications, and the ApplicationSet controller so only the four core pods run. Note that in the `argo/argo-cd` chart (`10.20.12`), ApplicationSet is scaled down via **`applicationSet.replicas=0`** (there is no `applicationSet.enabled` boolean key):

```bash
helm repo add argo https://argoproj.github.io/argo-helm
helm repo update

helm upgrade --install argocd argo/argo-cd \
  --namespace argocd --create-namespace \
  --set applicationSet.replicas=0 \
  --set dex.enabled=false \
  --set notifications.enabled=false \
  --set redis-ha.enabled=false \
  --wait --timeout 5m

kubectl get pods -n argocd
kubectl get crd | grep argoproj.io
```

```text
NAME                                 READY   STATUS    RESTARTS   AGE
argocd-application-controller-0      1/1     Running   0          108s
argocd-redis-864694766-s866m         1/1     Running   0          108s
argocd-repo-server-7fbcfbc7b-jldbg   1/1     Running   0          108s
argocd-server-6448f47c96-fdc7d       1/1     Running   0          108s

applications.argoproj.io                    Namespaced   v1alpha1(storage)   2026-12-19T08:14:41Z
applicationsets.argoproj.io                 Namespaced   v1alpha1(storage)   2026-12-19T08:14:41Z
appprojects.argoproj.io                     Namespaced   v1alpha1(storage)   2026-12-19T08:14:41Z
```

Each component owns a clean responsibility boundary:

- `argocd-repo-server`: Clones Git repositories and renders Kustomize overlays or Helm charts (covered in [Managing Kubernetes manifests with Helm vs Kustomize](/en/posts/kubernetes-helm-vs-kustomize-manifest-management/)) into plain Kubernetes manifests.
- `argocd-application-controller`: Compares rendered desired state against live API objects and performs sync operations.
- `argocd-server`: Exposes the web UI, gRPC/REST APIs, and `argocd` CLI endpoint.
- `argocd-redis`: Caches rendered manifests and cluster state to keep API server load low.

## Verifying Application sync and selfHeal drift recovery

To verify drift detection and automatic self-healing live, I deployed an `Application` targeting Argo CD's public example repository (`argoproj/argocd-example-apps`, `guestbook` path) with both `prune: true` and `selfHeal: true` enabled:

```yaml
# guestbook-app.yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: guestbook
  namespace: argocd
  finalizers:
    - resources-finalizer.argocd.argoproj.io
spec:
  project: default
  source:
    repoURL: https://github.com/argoproj/argocd-example-apps.git
    targetRevision: HEAD
    path: guestbook
  destination:
    server: https://kubernetes.default.svc
    namespace: lab-kn5-guestbook
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
```

> **Handle `resources-finalizer.argocd.argoproj.io` with care**: Including this finalizer enables **cascade deletion**—deleting the `Application` object causes Argo CD to delete every Kubernetes resource it created (`Deployment`, `Service`, and more). That is convenient for cleaning up lab environments, but in production an accidental `kubectl delete app` can wipe live workloads unless RBAC restricts deletion tightly.
{: .prompt-warning }

After applying `guestbook-app.yaml`, Argo CD created the `lab-kn5-guestbook` namespace and reached `Synced` / `Healthy` automatically:

```bash
kubectl apply -f guestbook-app.yaml
kubectl get app guestbook -n argocd
kubectl get deploy,svc,pods -n lab-kn5-guestbook
```

```text
NAME        SYNC STATUS   HEALTH STATUS
guestbook   Synced        Healthy

NAME                           READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/guestbook-ui   1/1     1            1           25s

NAME                   TYPE        CLUSTER-IP     EXTERNAL-IP   PORT(S)   AGE
service/guestbook-ui   ClusterIP   10.96.185.72   <none>        80/TCP    25s

NAME                                READY   STATUS    RESTARTS   AGE
pod/guestbook-ui-6d476cf4df-xb2lq   1/1     Running   0          25s
```

Now simulate an unauthorized manual change—scaling `guestbook-ui` to 3 replicas directly with `kubectl scale`—and watch how Argo CD responds:

```bash
kubectl scale deployment guestbook-ui -n lab-kn5-guestbook --replicas=3
kubectl get deploy guestbook-ui -n lab-kn5-guestbook

# Wait ~5 seconds for selfHeal to reconcile and inspect events
sleep 5
kubectl get deploy guestbook-ui -n lab-kn5-guestbook
kubectl get app guestbook -n argocd
kubectl get events -n argocd --field-selector involvedObject.name=guestbook --sort-by='.lastTimestamp'
```

```text
deployment.apps/guestbook-ui scaled
NAME           READY   UP-TO-DATE   AVAILABLE   AGE
guestbook-ui   1/3     3            1           25s

# ~4 seconds later after selfHeal automatically reconciled
NAME           READY   UP-TO-DATE   AVAILABLE   AGE
guestbook-ui   1/1     1            1           30s

NAME        SYNC STATUS   HEALTH STATUS
guestbook   Synced        Healthy

LAST SEEN   TYPE     REASON               OBJECT                  MESSAGE
5s          Normal   OperationStarted     application/guestbook   Initiated automated sync to '8088f4c0d970abb09e250248cc97e35623447cb5'
5s          Normal   ResourceUpdated      application/guestbook   Updated sync status: Synced -> OutOfSync
5s          Normal   ResourceUpdated      application/guestbook   Updated health status: Healthy -> Progressing (Caused by apps/Deployment:lab-kn5-guestbook/guestbook-ui)
5s          Normal   OperationCompleted   application/guestbook   Partial sync operation to 8088f4c0d970abb09e250248cc97e35623447cb5 succeeded
5s          Normal   ResourceUpdated      application/guestbook   Updated sync status: OutOfSync -> Synced
5s          Normal   ResourceUpdated      application/guestbook   Updated health status: Progressing -> Healthy
```

Because `argocd-application-controller` watches live cluster resources directly, it did not wait for the default 3-minute Git polling interval. Within seconds of `kubectl scale --replicas=3`, Argo CD flagged `Synced -> OutOfSync`, triggered an automated partial sync back to commit `8088f4c0...`, and restored `guestbook-ui` to `1/1`.

Keep the two `syncPolicy.automated` flags clear in your mind before enabling both everywhere:

| Automated option | Default | Behavior | Operational safeguard |
| :--- | :---: | :--- | :--- |
| `prune: true` | `false` | Deletes cluster resources that were removed from Git | Protect stateful PVCs or databases with `argocd.argoproj.io/sync-options: Prune=false` |
| `selfHeal: true` | `false` | Reverts manual `kubectl edit`/`scale` drift back to Git | Omit `spec.replicas` on HPA-managed Deployments so Argo CD never fights autoscaling |

### Sync options, webhooks, and ordered Sync Waves

Beyond basic `prune` and `selfHeal`, three practical Argo CD features bridge the gap between a local demo and a production delivery pipeline:

- **Git webhooks vs. 3-minute polling**: While cluster-side drift triggers `selfHeal` almost instantly via Kubernetes watch events, new Git commits are polled every 3 minutes by default. Configuring a GitHub or GitLab webhook pointing at `argocd-server` cuts commit-to-sync latency from minutes down to a few seconds without hammering your Git provider's rate limits.
- **`ServerSideApply=true` for large CRDs**: Standard client-side `kubectl apply` stores the entire manifest inside the `kubectl.kubernetes.io/last-applied-configuration` annotation, which fails once large CRDs (such as `kube-prometheus-stack` or Envoy Gateway) exceed Kubernetes's 262 KB annotation limit. Adding `ServerSideApply=true` under `syncPolicy.syncOptions` delegates field ownership cleanly to the API server.
- **Sync Hooks and Sync Waves**: When an application release requires running a database schema migration `Job` before rolling out the new `Deployment`, annotate the Job with `argocd.argoproj.io/hook: PreSync` (or assign ordered `argocd.argoproj.io/sync-wave: "-1"`, `"0"`, `"1"` values). Argo CD waits for each wave to become Healthy before advancing to the next tier.

## App-of-Apps vs. ApplicationSet and when to hold off

Once you operate more than a handful of microservices across multiple environments, hand-editing individual `Application` manifests stops scaling:

- **App-of-Apps pattern**: A single root `Application` points at a Git folder containing child `Application` YAML files. Easy to bootstrap, but repetitive when multiplying dozens of services across multiple clusters.
- **ApplicationSet (`applicationsets.argoproj.io`)**: Uses generators (Git directory structures, cluster labels, or PR lists) to stamp out `Application` resources dynamically from one template—the standard choice for multi-cluster GitOps (simply set `applicationSet.replicas=1` or higher when enabling it).

Equally, recognize **when Argo CD is overkill**. If you maintain one or two small hobby services on a single cluster that barely change once a month, running and upgrading the Argo CD control plane (controller, repo-server, server, Redis) adds operational overhead for little return. Adopt GitOps once multiple engineers deploy frequently, promote releases across environments, or require strict auditability. Even then, start with manual sync plus drift visibility (`OutOfSync` alerts in Slack) for a week or two before flipping `prune: true` and `selfHeal: true` on for stateful production namespaces.

## Production security and workflow checklist

- **Split application source and manifest repositories**: Keeping Kubernetes YAML in a dedicated config repository prevents CI image-tag commits from triggering recursive build loops and lets platform teams enforce separate `CODEOWNERS` approvals.
- **Never commit plaintext Secrets to Git**: Store secret references through External Secrets Operator (ESO) backed by AWS Secrets Manager/Vault, or commit encrypted `SealedSecret` objects instead.
- **Prevent HPA sync loops under `selfHeal: true`**: As demonstrated above, `selfHeal` immediately overwrites live `spec.replicas` changes. Omit `spec.replicas` from Git manifests for HPA-managed Deployments—or add `/spec/replicas` to `spec.ignoreDifferences`—as covered in [Configuring Kubernetes HPA autoscaling and PodDisruptionBudgets](/en/posts/kubernetes-hpa-autoscaling-and-pdb-availability/).
- **Isolate teams with `AppProject`**: Replace `project: default` with team-scoped `AppProject` resources that whitelist only approved `sourceRepos`, target clusters, and destination namespaces.
- **Preview live cluster impact before merging**: Pair Argo CD with pull-request diff checks (`argocd app diff --local` in CI or dry-run Kustomize/Helm renders) so reviewers see the exact Kubernetes fields changing before a merge triggers automated sync. When a production rollout needs a temporary freeze—for example, during a major database migration—pause automated sync cleanly through an Argo CD Sync Window rather than manually patching live Deployments behind Git's back.

## References

{% linkpreview "https://argo-cd.readthedocs.io/en/stable/operator-manual/architecture/" %}

{% linkpreview "https://argo-cd.readthedocs.io/en/stable/user-guide/auto_sync/" %}

{% linkpreview "https://argo-cd.readthedocs.io/en/stable/user-guide/application-set/" %}
