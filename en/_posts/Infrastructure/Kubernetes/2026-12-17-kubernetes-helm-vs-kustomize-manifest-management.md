---
title: "Managing Kubernetes manifests with Helm vs Kustomize"
description: "Compare Helm v4 chart releases and Kustomize v5.8 overlays on a local kind cluster, with clear criteria for choosing or combining both tools."
date: 2026-12-17 09:00:00 +0900
tags: [kubernetes, configuration, ci-cd, automation]
alt_url: /posts/kubernetes-helm-vs-kustomize-manifest-management/
mermaid: true
---

> Copying raw `Deployment` and `Service` YAML files across `dev`, `stage`, and `prod` folders quickly breeds configuration drift. Testing **Helm v4** release management alongside **Kustomize v5.8** overlays on a 3-node `kind` cluster shows where each tool shines, where each breaks down, and how teams combine them in production.

> All commands and outputs below were verified on `kind v0.33.0`, `Kubernetes v1.37.0` (`containerd://2.3.4`), `kubectl v1.36.1` (`Kustomize v5.8.1`), and `Helm v4.3.2`.
{: .prompt-info }

## Why copying raw YAML breaks down across environments

In [Verifying Kubernetes Pods, ReplicaSets, and Deployments on a local kind cluster](/en/posts/kubernetes-kind-pod-replicaset-deployment-basics/), applying a single manifest with `kubectl apply -f` worked fine for learning and quick prototypes. The moment a service has to run consistently across development, staging, and production clusters, copying raw YAML files into environment folders turns into a maintenance trap.

The pain shows up in three predictable ways:

- Most of every manifest repeats identical spec boilerplate—labels, selectors, ports, probes, and container security defaults—while only `replicas`, image tags, resource budgets, and `ConfigMap` values change per environment.
- Operational hardening applied during an incident in production (such as tightening `securityContext`, adding a `readinessProbe`, or adjusting graceful shutdown hooks) quietly falls out of sync with staging and development folders, creating silent **configuration drift**.
- Rolling back a coordinated change across a `Deployment`, `Service`, `ConfigMap`, and `HTTPRoute`—or upgrading third-party cluster add-ons such as Prometheus, Envoy Gateway, or Argo CD—becomes a manual, error-prone sequence of `kubectl apply` commands.

The Kubernetes ecosystem converged on two complementary philosophies to solve this. **Helm** treats manifests as parameterized packages (Charts) rendered with Go templates and `values.yaml`, storing versioned release history inside the cluster. **Kustomize** avoids template syntax completely: you keep valid, deployable plain YAML in a `base/` directory and layer environment-specific transformations (`overlays/`) on top declaratively.

```mermaid
flowchart TD
    subgraph Kustomize["Kustomize (template-free overlay patches)"]
        KB["kustomize/base/deployment.yaml<br/>(valid plain YAML)"] --> KO["kustomize/overlays/prod/kustomization.yaml<br/>(namePrefix · replicas · images)"]
        KO --> KA["kubectl apply -k kustomize/overlays/prod"]
    end
    subgraph Helm["Helm (packaging · templates · release history)"]
        HC["templates/*.yaml + values.yaml"] --> HR["helm upgrade --install<br/>(render + store release revision)"]
        HR --> HHist["helm history / helm rollback"]
    end
```

## Verifying Kustomize overlays with kubectl apply -k

Kustomize is built directly into `kubectl` (`kubectl kustomize` for rendering and `kubectl apply -k` for deployment), so you do not need to install or version a separate CLI binary on developer machines or CI runners. The core rule is simple: `base/` must remain valid Kubernetes YAML on its own, and `overlays/prod/` declares only the production deltas.

```yaml
# kustomize/base/deployment.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
spec:
  replicas: 1
  selector:
    matchLabels:
      app: web
  template:
    metadata:
      labels:
        app: web
    spec:
      containers:
        - name: nginx
          image: nginx:1.27-alpine
          ports:
            - containerPort: 80
```

```yaml
# kustomize/base/kustomization.yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - deployment.yaml
```

```yaml
# kustomize/overlays/prod/kustomization.yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namespace: lab-kn1-kust
namePrefix: prod-
resources:
  - ../../base
replicas:
  - name: web
    count: 3
images:
  - name: nginx
    newTag: 1.30-alpine
```

Before touching the cluster, I previewed the rendered manifest with `kubectl kustomize` and then applied the overlay directly against the `kind` cluster:

```bash
kubectl create ns lab-kn1-kust
kubectl kustomize kustomize/overlays/prod | grep -E 'name:|namespace:|replicas:|image:'
kubectl apply -k kustomize/overlays/prod
kubectl -n lab-kn1-kust rollout status deploy/prod-web --timeout=60s
```

```text
  name: prod-web
  namespace: lab-kn1-kust
  replicas: 3
      - image: nginx:1.30-alpine
        name: nginx
deployment.apps/prod-web created
deployment "prod-web" successfully rolled out
```

Without editing a single line of `base/deployment.yaml`, Kustomize prefixed the resource name (`prod-web`), scaled replicas from `1` to `3`, updated the container image tag to `1.30-alpine`, and scoped the object into `lab-kn1-kust`. Because there are no `{{ ... }}` placeholders or whitespace-trimming directives, every file passes standard YAML schema validation in editors and reads cleanly in pull requests.

When built-in transformers like `replicas` or `images` are not enough, Kustomize also supports Strategic Merge Patches and RFC 6902 JSON patches under `patches:`. That lets you inject a sidecar container, tune resource limits, or add cloud-specific annotations in production while keeping the shared base untouched.

## Verifying Helm v4 upgrades and release rollbacks

Where Kustomize focuses on patching local manifests, Helm focuses on **packaging and release lifecycle management**. Every installation or upgrade is stored inside the target namespace (as a compressed `Secret` by default), giving you a queryable revision history and one-command rollbacks across every resource in the chart.

I scaffolded a minimal chart with `helm create`, installed Revision 1, upgraded to Revision 2, and rolled back to Revision 1 on `kind`:

```bash
helm create mychart
kubectl create ns lab-kn1-helm

# Revision 1: nginx:1.27-alpine, 2 replicas
helm upgrade --install demo-web ./mychart \
  -n lab-kn1-helm \
  --set replicaCount=2 --set image.repository=nginx --set image.tag=1.27-alpine \
  --wait --timeout 60s

# Revision 2: nginx:1.30-alpine, 3 replicas
helm upgrade demo-web ./mychart \
  -n lab-kn1-helm \
  --set replicaCount=3 --set image.repository=nginx --set image.tag=1.30-alpine \
  --wait --timeout 60s

helm history demo-web -n lab-kn1-helm

# Roll back to Revision 1 -> creates Revision 3
helm rollback demo-web 1 -n lab-kn1-helm --wait --timeout 60s
helm history demo-web -n lab-kn1-helm
```

```text
REVISION  UPDATED                   STATUS      CHART          APP VERSION  DESCRIPTION
1         Sat Dec 19 14:39:56 2026  superseded  mychart-0.1.0  1.16.0       Install complete
2         Sat Dec 19 14:40:02 2026  superseded  mychart-0.1.0  1.16.0       Upgrade complete
3         Sat Dec 19 14:40:05 2026  deployed    mychart-0.1.0  1.16.0       Rollback to 1
```

Notice two practical details here. First, rolling back to Revision 1 does not erase Revision 2; Helm records the rollback as **Revision 3** so your audit trail stays intact. Second, unlike `kubectl rollout undo deployment/...`, `helm rollback` restores the entire release atomically—including `Service`, `ConfigMap`, `ServiceAccount`, and routing resources that changed together. If you want an automated rollback whenever pods fail to reach Ready before `--timeout` expires, pass `--rollback-on-failure` to `helm upgrade`.

> **Helm v4 flag change**: In Helm v3, teams commonly used `helm upgrade --atomic` for automatic rollback on failure. Verified on `Helm v4.3.2`, `--atomic` now prints `Flag --atomic has been deprecated, use --rollback-on-failure instead`. Use `--rollback-on-failure` in new CI scripts and automation.
{: .prompt-warning }

## Helm vs. Kustomize decision matrix

The two tools are rarely an all-or-nothing choice. Their trade-offs line up cleanly across five operational dimensions:

| Dimension | Helm (v4) | Kustomize (v5.8) |
| :--- | :--- | :--- |
| **Core model** | Go template rendering + `values.yaml` injection | Plain YAML `base` + declarative `overlays` |
| **Ecosystem & packaging** | OCI/HTTP chart repositories; de facto standard for third-party add-ons | No chart registry or release store; Git-native |
| **Release history & rollback** | Built-in cluster revisions (`helm history` / `rollback`) | Relies on Git history and GitOps controllers (Argo CD, Flux) |
| **Readability & debugging** | Deep `if`/`range`/`nindent` conditionals become hard to debug | Every file is valid YAML; straightforward diffs and reviews |
| **Patching unexposed fields** | Requires forking or post-rendering if a chart omits a value key | Arbitrary Strategic Merge or JSON 6902 patches on any field |

In day-to-day operations, most teams settle on a pragmatic split:

1. **Third-party cluster add-ons (Prometheus, Envoy Gateway, Argo CD, cert-manager)**: Install and upgrade through **Helm** using official upstream charts distributed over OCI or HTTPS repositories. Rewriting complex upstream operator manifests by hand rarely pays off.
2. **In-house application services**: Use **Kustomize** when environment differences come down to replica counts, container image tags, `ConfigMap` settings, and resource budgets. Engineers can inspect plain YAML directly without debugging nested Go template indentation.
3. **Hybrid GitOps pattern**: Render an upstream Helm chart (via `helm template` or Kustomize's `helmCharts` generator) and layer a small Kustomize overlay on top to inject organization-specific annotations, network policies, or sidecar containers without forking the upstream chart.

It is equally important to recognize **when to skip one or both tools**:

- If you only run one or two small services in a single cluster, authoring and maintaining a custom in-house Helm chart adds templating overhead with almost no payoff. Plain YAML—or a minimal Kustomize `base/overlays` layout—keeps onboarding faster and reviews simpler.
- Avoid stuffing dozens of unrelated internal microservices into a single mega "umbrella" Helm chart full of deeply nested `if/else` conditionals. Once template logic takes longer to trace than the Kubernetes specs themselves, split the chart or move environment overrides into Kustomize overlays.

## Production pitfalls and checklist

- **Avoid ad-hoc `--set` overrides in production**: Passing `--set` flags manually from a terminal causes cluster state to diverge from Git. Commit environment configuration in `values-prod.yaml` and deploy exclusively with `-f` so every change has a Git diff.
- **Use Kustomize `configMapGenerator` for automatic rollouts**: Updating a raw `ConfigMap` does not restart pods that already mounted it. `configMapGenerator` appends a short content hash to the ConfigMap name and rewrites the `Deployment` reference automatically, triggering a clean rolling update.
- **Render and diff during pull requests**: Run `kubectl diff -k kustomize/overlays/prod` or `helm diff upgrade` in CI before merging so reviewers verify the exact Kubernetes objects that will change, not just template inputs.
- **Lock down Helm release Secrets via RBAC**: Helm stores full rendered manifests (including any Secret values passed in `values.yaml`) inside `sh.helm.release.v1.*` Secrets in the target namespace. Restrict read access to deployment service accounts and never commit plaintext credentials into `values.yaml`.
- **Pair manifest tools with GitOps when scaling teams**: Once multiple engineers deploy daily, running `helm upgrade` or `kubectl apply -k` from laptops becomes risky. Feeding Kustomize overlays or Helm charts into a controller like Argo CD ensures Git stays the single source of truth.

## References

{% linkpreview "https://helm.sh/docs/topics/charts/" %}

{% linkpreview "https://kubernetes.io/docs/tasks/manage-kubernetes-objects/kustomization/" %}

{% linkpreview "https://kubectl.docs.kubernetes.io/references/kustomize/" %}
