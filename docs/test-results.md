# Test results (laptop lab)

The first sections are from the first, hand-built lab cluster (`master1/2/3`); references there to "README Section N" and old file paths point to the repository at commit `4427082`. The last section is the rebuild and upgrade made with this automation.
 
Last updated: 2026-12-01 (evening). How to rebuild and operate everything is in `README.md`. This file records **what was tested, what was measured, and what is still open**. Status values: **Verified** (run on this setup) and **Not yet run**.
 
Setup in one line: three Oracle Linux 9.9 VMs (2 vCPU, 3 GB RAM, 25 GB disk) on one Windows laptop, Kubespray v2.32.0 driven from WSL2, stacked etcd (kubeadm), HAProxy plus keepalived on the masters (VIP 192.168.50.10), Cilium.
 
## 1. Test log
 
| # | Test | Status | Result |
|---|---|---|---|
| 1 | Build the cluster from clean OS with `cluster.yml` | Verified | 20 min 48 s, all three nodes `failed=0` (Kubernetes 1.35.8) |
| 2 | `reset.yml` then a clean `cluster.yml` | Verified | reset about 5 min; a re-run on top of a failed run does not work, reset first (README Section 8) |
| 3 | API certificate contains VIP and API name | Verified | `openssl x509 ... subjectAltName` shows both |
| 4 | etcd health after build | Verified | 3 members, one leader, equal RAFT TERM, `ERRORS` empty |
| 5 | Graceful loss of the VIP and etcd-leader node | Verified | VIP moved to master2, API reachable, new etcd leader elected, 3-replica Deployment scheduled, Cilium pod networking worked; node rejoined by itself |
| 6 | Hard power-off of the VIP holder, TCP health check | Verified | API disturbance about 14 to 18 s (keepalived about 4 s, HAProxy detection the rest) |
| 7 | etcd snapshot save and inspect | Verified | 805 keys, revision 4675 (restore drill not run) |
| 8 | Powered-off checkpoint of all VMs and cold start | Verified | checkpoint `cluster-1.35.8-ready`; all nodes and pods healthy after start |
| 9 | Rolling upgrade 1.35.8 to 1.36.4 (`upgrade-cluster.yml`) | Verified | 53 min 20 s, all `failed=0`, nodes `Ready` on v1.36.4, etcd healthy |
| 10 | Test workload (nginx Deployment) around the upgrade | Verified (partly) | answered in the browser before the upgrade; all pods `Running` after it. Browser re-check after the upgrade is not recorded here |
| 11 | API availability during the upgrade (TCP check) | Verified (problem found) | intermittent `000` and `500` through the VIP for about 106 to 151 s per node |
| 12 | HAProxy HTTPS `/readyz` check rolled out to all masters | Verified | every node returns 200 on `/readyz`; config present on all three |
| 13 | Hard power-off of the VIP holder, `/readyz` check, on 1.36.4 | Verified | outage about 9 to 10 s; node rejoined, VIP back by preemption, etcd synced |
| 14 | `kubectl` from WSL through the VIP | Verified | `kubectl get nodes` works with `--server https://192.168.50.10:8443` |
| 15 | Certificate expiry check | Verified | all leaf certificates 364 days after the upgrade, CAs about 9 years |
| 16 | Manual certificate renew on one node | Verified | serial changed; four control-plane containers recreated; apiserver serves the new serial |
| 17 | Drain with PodDisruptionBudget `minAvailable: 2` | Verified | pod moved in 2 s, 54 s probe with zero failures |
| 18 | Drain with a PDB that allows zero disruptions | Verified | drain blocked, node left cordoned; released by lowering the PDB |
| 19 | etcd snapshot restore into a throwaway etcd | Verified | deleted ConfigMap came back, 608 keys under `/registry/` |
| 20 | Two of three nodes hard powered off (quorum loss) | Verified | API unavailable about 6 min; NodePort answered about 1 in 3; recovered after one node returned |
| 21 | Full recovery after the quorum test | Verified | three nodes `Ready`, three etcd members, equal RAFT INDEX, one leader |
 
## 2. Measured numbers
 
| Measurement | Value | Notes |
|---|---|---|
| Fresh build | 20 min 48 s | run 5, tmux, downloads included |
| Reset | about 5 min | keeps HAProxy and keepalived |
| Rolling upgrade, 3 control-plane nodes | 53 min 20 s | one minor version, per-node confirm enabled |
| Hard failover, TCP check (`inter 3s fall 3`) | about 14 to 18 s | one run, probes about 2 to 3 s apart |
| Hard failover, `/readyz` check (`inter 2s fall 2`) | about 9 to 10 s | one run, plus or minus 2 s |
| API errors during upgrade, TCP check | 106 to 151 s per node | ended when HAProxy marked the node DOWN |
| API outage with two of three etcd members down | about 6 min | until one node returned; quorum back about 45 s (plus or minus 15 s) after that node's power-on |
| Drain of a node with a satisfied PDB | seconds, 0 failed requests in 54 s | one replica per node, `minAvailable: 2` |
| Certificate validity after upgrade | 364 days (leaf), about 9 years (CA) | renewed by `kubeadm upgrade` |
 
All failover numbers come from a single run each. Repeat them before quoting them as a rule.
 
## 3. Findings
 
1. **TCP load balancer check is not enough for kube-apiserver.** The port opens before the apiserver is ready, so HAProxy keeps routing to a node that cannot serve. An HTTPS `/readyz` check with `on-marked-down shutdown-sessions` fixed the detection part (README Section 3).
2. **Re-running `cluster.yml` after a failure past `kubeadm init` does not heal the cluster.** Kubespray waits for nodes to be Ready, but Cilium is installed in a later play, so the wait fails. Use `reset.yml` then a clean run.
3. **`upgrade_node_confirm` must be a JSON boolean**, and its prompt is invisible when the output goes through `tee` (the log just goes silent).
4. **Consistent checkpoints** need all three VMs powered off once etcd holds data; restore all three or none.
5. **Kubespray v2.32.0 tops out at Kubernetes 1.36.4.** A newer patch release needs a newer Kubespray tag, and Kubespray's own notes say to move one tag at a time.
6. **A running cluster does not depend on the Kubespray directory.** Kubespray is needed only to change the cluster.
7. **Upgrade renews certificates; nothing else does by default.** `auto_renew_certificates` is `false`. After a renew the control-plane processes must be restarted; check with `crictl ps`, not with `kubectl` pod ages.
8. **A PodDisruptionBudget with zero allowed disruptions blocks `drain` and therefore the upgrade** (Kubespray: `drain_timeout` 360 s, `drain_retries` 3), and leaves the node cordoned. Check all PDBs before an upgrade.
9. **A restorable snapshot was proven** by restoring into a throwaway etcd and finding deleted data again. Recovery of the live cluster was not tried.
10. **Without etcd quorum the API is down, running pods keep running, but nothing heals.** Service endpoints go stale, so traffic still reaches dead pods (about one request in three succeeded). `kubectl` on the masters uses the VIP and is down too. One returning control-plane node restored quorum.
11. **Host RAM limits the lab.** After stopping a VM, Windows may not be able to give 3 GB back (`Not enough memory in the system`).
## 4. Not yet run
 
1. Fresh bootstrap with the new `/readyz` health check.
2. Complete upgrade re-run from `cluster-1.35.8-ready` with the new check, to compare API disturbance with test 11.
3. Kubespray tag upgrade rehearsal (old tag to `v2.32.0`, then a Kubernetes upgrade).
4. Recovery of the live three-member etcd cluster from a snapshot.
5. `auto_renew_certificates` enabled (and what its script does after renewing).
6. VM creation automated (golden image from the `clean-os` checkpoint, cloud-init, one command per runbook).
## 5. Evidence (kept outside the repo)
 
The numbers above were read from run logs in `~/k8s-lab/` (`cluster-run-5.log`, `reset-1.log`, `upgrade-run-2.log`, `upgrade-probe-1.log`, `failover-test-1.log`, `failover-test-2.log`, `pdb-test-a.log`, `quorum-test-1.log`, `quorum-test-2.log`). Those logs were deleted on 2026-12-02 when the old cluster was retired; this file is now the record. etcd snapshots in `~/k8s-lab/backups/` contain every Secret and are never committed.
 
## 6. Conclusions: PoC versus production
 
To be written by the author after the open tests above. The README Section 9 (deviations) is the raw material.
 
## New automation: rebuild and upgrade on fresh VMs (2026-12-03)

Setup: 3 masters (`ha`), **2.5 GB RAM** and 2 vCPU each, Oracle Linux 9.9 golden image, one laptop.

| Step | Result | Time |
|---|---|---|
| VM creation from the golden image (`hyperv-vms.ps1`) | 3 VMs answer ping | 214 s |
| Cluster build, Kubespray v2.31.0, Kubernetes 1.35.4 (`cluster.yml`) | `failed=0`; `cluster-test.sh`: 0 FAIL | 23 min 45 s |
| etcd snapshot before the upgrade | saved and copied to WSL (restore not run) | - |
| Rolling upgrade to Kubespray v2.32.0, Kubernetes 1.36.4 | `failed=0`; containerd 2.2.3 -> 2.3.5 | 57 min 56 s, about 14 min of it waiting at the per-node confirmation |
| `cluster-test.sh` after cleanup | 0 FAIL; WARN: restarts, encryption/audit off; SKIP: StorageClass, IngressClass, metrics | - |

Availability during the upgrade (probe, 5530 rounds):

| Target | Failed rounds |
|---|---|
| API via VIP, `/readyz` | 23; two longer gaps of about 4 s and 5 s |
| NodePort on master1 / master2 / master3 | 2 / 1 / 1 |
| All targets failing in the same round | 0 |

Problems seen:

- The first upgrade attempt hung in the download phase (one SSH task to master3, about 1.5 h, no node touched yet). Cause not established. Interrupted, closed the old SSH connections, ran again: OK.
- Right after the upgrade: many pods of the probe workload `Evicted` with `MemoryPressure`, and etcd commit time about 180-240 ms (before the upgrade about 27 ms). A few minutes later: no failing pods, etcd about 27-40 ms. Which node had the pressure was not checked.
- `kube-apiserver` on master1 showed 4 restarts after the upgrade. Reason not checked.

Lesson: 2.5 GB per control-plane node (with workloads) is too tight for comfortable upgrades.
