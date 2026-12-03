# Cluster acceptance checklist (before real workload)

Use it on a new cluster. Passing `scripts/cluster-test.sh` means "built correctly", not "ready for production".

`scripts/cluster-test.sh <topology>` automates tests 1-9 and the checks in 20 and 21; for 10, 11 and metrics in 12 it reports what is installed. The test numbers in its output are its own.

- **Lab** column: state on the new `ha` lab cluster (Kubernetes 1.35.4, 2026-12-03).
- **Legacy** = tested only on the old lab cluster (`test-results.md`); repeat it on every new cluster.
- `scripts/cluster-test.sh` ran on the new cluster on 2026-12-03 with 0 FAIL. The other commands below have **not been run** there.
- Tests marked **disruptive** run only before workload goes live, or in a maintenance window.

## 1. Basic health

| # | Test | Pass when | Lab |
|---|---|---|---|
| 1 | Nodes (lab-hyperv.md 3.6) | all `Ready`, expected version | OK |
| 2 | Pods  | all `Running`, `READY` n/n, restarts not growing | OK (apiserver and controller-manager: 1 restart each, cause not checked) |
| 3 | API `/readyz`  | `ok` | OK |
| 4 | etcd status  | 3 members, 1 leader, equal term, no errors | OK |
| 5 | HAProxy, keepalived, VIP  | active; VIP on exactly one node | OK |
| 6 | Cilium  | agents `OK`, all nodes reachable | OK |
| 7 | Deployment, NodePort, cluster DNS  | rollout done, `200` on every node, name resolves | OK |

## 2. Functions not yet tested

| # | Test | Pass when | Lab |
|---|---|---|---|
| 8 | External DNS from a pod | name resolves | OK (cluster-test.sh) |
| 9 | NetworkPolicy deny rule | blocked traffic really fails, allowed traffic works | OK: deny blocks, allow passes (cluster-test.sh) |
| 10 | Storage: StorageClass, PVC, data survives pod move | data still there | No StorageClass installed |
| 11 | Ingress / LoadBalancer for outside traffic | app reachable by its real name with TLS | No IngressClass installed; LoadBalancer not checked |
| 12 | Metrics (`kubectl top nodes`), monitoring, alerts, log collection | data visible, a test alert arrives | metrics-server not installed; monitoring and logging not checked |

```bash
kubectl run net --rm -i --restart=Never --image=busybox:1.36 -- nslookup kubernetes.io
kubectl get storageclass,ingressclass
kubectl top nodes
```

## 3. Resilience (disruptive)

Keep a probe running (VIP `/readyz` and a NodePort) and record the downtime.

| # | Test | Pass when | Lab |
|---|---|---|---|
| 13 | Drain and uncordon one node | workload moves, no failed requests | Legacy |
| 14 | Graceful reboot of one node | rejoins by itself | Legacy |
| 15 | Hard power-off of the VIP holder | VIP moves, API back in seconds, node rejoins | Legacy |
| 16 | Full cold start of all nodes | everything healthy without manual fixes | Legacy |
| 17 | Two of three masters down (quorum loss) | behaviour understood, recovers when a node returns | Legacy |

## 4. Backup, security, operations

| # | Test | Pass when | Lab |
|---|---|---|---|
| 18 | etcd snapshot, copied off the node (operations.md, "etcd snapshot") | `etcdutl snapshot status` reads it | Legacy |
| 19 | Restore the snapshot | deleted object comes back | Legacy, throwaway etcd only. **Restore of a live 3-member cluster was never tested** |
| 20 | Certificate expiry and renewal plan | dates known, renewal owner and date set | Expiry OK on the new cluster (364 days min); renewal plan: Legacy |
| 21 | Secrets encryption at rest, API audit log | enabled if policy requires | Both **not enabled** |
| 22 | RBAC, Pod Security, admin kubeconfig handling, no weak passwords | reviewed | Not checked |
| 23 | Resource requests/limits, PodDisruptionBudgets | set for every workload; no PDB with 0 allowed disruptions | Legacy (PDB drain) |
| 24 | Load test at expected traffic | headroom on CPU, RAM, disk latency | Not run |
| 25 | Rolling upgrade | all `failed=0`, downtime measured | OK 1.35.4 -> 1.36.4 (test-results.md) |
| 26 | Add and remove a node | cluster healthy after both | Not run |

```bash
ansible kube_control_plane -i "$INVENTORY" -b -m command -a '/usr/local/bin/kubeadm certs check-expiration'
ansible kube_control_plane -i "$INVENTORY" -b -m shell -a 'grep -cE "encryption-provider-config|audit-log-path" /etc/kubernetes/manifests/kube-apiserver.yaml || true'
```

## 5. What this lab cannot prove

- All 3 masters are VMs on one laptop: no real failure domains, shared disk, power and network.
- 2.5 GB RAM per node and masters also run workloads: no capacity or performance conclusion.
- Timings measured here do not carry over to production hardware.
